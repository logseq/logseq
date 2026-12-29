(* Splice a worker outliner-op delta ({rev, blocks, deleted, children})
   into the route page's block tree — the OCaml mirror of cljs
   subs.cljs apply-delta!: canonical block rows replace fields,
   tombstones drop nodes, and per-parent membership patches remove /
   reorder / move children. Untouched subtrees keep their identity so
   the keyed reconcile only repaints the changed rows. *)

module SMap = Stdlib.Map.Make (String)
module SSet = Stdlib.Set.Make (String)
module ISet = Stdlib.Set.Make (Int)

let ( let* ) = Ui_task.( let* )

type patch =
  { base_rev : int
  ; remove : SSet.t
  ; upsert : (string * string) list (* uuid, order — pre-sorted by worker *)
  }

(* splice outcome: [Unchanged] — the delta is irrelevant to this store
   (foreign page/parent — nothing visible changed, no refresh at all);
   [Applied] — merged in place; [Failed] — relevant but could not
   splice (non-contiguous base rev, missing nodes) — caller refetches
   only the affected page/day, never the whole route *)
type 'a splice =
  | Unchanged
  | Applied of 'a
  | Failed

type parsed =
  { rev : int
  ; canon : Wire.t SMap.t
  ; deleted : SSet.t
  ; patches : patch SMap.t
  }

let uuid_pairs (w : Wire.t) : (string * Wire.t) list =
  match w with
  | Wire.Map kvs ->
      List.filter_map
        (fun (k, v) ->
          match k with
          | Wire.Uuid u | Wire.String u -> Some (u, v)
          | _ -> None)
        kvs
  | _ -> []

(* ordered_operations items: [uuid order] pairs *)
let pair_items (w : Wire.t) : (string * string) list =
  List.filter_map
    (fun item ->
      match Wire.elems item with
      | [ u; o ] -> (
          match (Wire.as_uuid u, Decode.order_str_of_wire o) with
          | Some uuid, Some order -> Some (uuid, order)
          | _ -> None)
      | _ -> None)
    (Wire.elems w)

(* Revision checks and subscription invalidation only need the envelope.
   Keep the same required fields as a full splice without indexing rows. *)
let delta_fields delta =
  match
    ( Wire.map_get_int delta "rev"
    , Wire.get delta "blocks"
    , Wire.get delta "deleted"
    , Wire.get delta "children" )
  with
  | Some rev, Some blocks, Some deleted, Some children ->
      Some (rev, blocks, deleted, children)
  | _ -> None

let parse (delta : Wire.t) : parsed option =
  match delta_fields delta with
  | Some (rev, blocks_w, deleted_w, children_w) ->
      let canon =
        List.fold_left
          (fun m (u, w) -> SMap.add u w m)
          SMap.empty (uuid_pairs blocks_w)
      in
      let deleted =
        List.fold_left
          (fun s (u, _) -> SSet.add u s)
          SSet.empty (uuid_pairs deleted_w)
      in
      let patches =
        List.fold_left
          (fun m (parent, pw) ->
            match Wire.map_get_int pw "base-rev" with
            | Some base_rev ->
                SMap.add parent
                  { base_rev
                  ; remove =
                      SSet.of_list
                        (List.map fst
                           (pair_items
                              (Option.value (Wire.get pw "remove")
                                 ~default:Wire.Nil)))
                  ; upsert =
                      pair_items
                        (Option.value (Wire.get pw "upsert")
                           ~default:Wire.Nil)
                  }
                  m
            | None -> m)
          SMap.empty (uuid_pairs children_w)
      in
      Some { rev; canon; deleted; patches }
  | None -> None

(* rev of the tx that produced the current materialized page state —
   children patches carry the base-rev they were computed against and
   can only splice onto a state at exactly that rev *)
let basis : int option ref = ref None
let applied : ISet.t ref = ref ISet.empty
let materialization_epoch = ref 0

type apply_checkpoint =
  { checkpoint_epoch : int
  ; checkpoint_basis : int option
  ; checkpoint_applied : ISet.t
  }

let checkpoint_apply () =
  { checkpoint_epoch = !materialization_epoch
  ; checkpoint_basis = !basis
  ; checkpoint_applied = !applied
  }

let checkpoint_current checkpoint =
  checkpoint.checkpoint_epoch = !materialization_epoch

(* Only the serialized apply queue may restore an unpublished attempt.
   A fresh load invalidates its checkpoint instead of reviving old state. *)
let restore_unpublished checkpoint =
  if not (checkpoint_current checkpoint) then false
  else begin
    basis := checkpoint.checkpoint_basis;
    applied := checkpoint.checkpoint_applied;
    true
  end

(* op responses skipped while an editor is open — their deltas stay
   queued so the next refresh (or broadcast) merges the saves they
   carried before committing a stale model *)
let deferred : Wire.t list ref = ref []

let stash_deferred (d : Wire.t) = deferred := !deferred @ [ d ]

let drain_deferred () =
  let ds = !deferred in
  deferred := [];
  ds

let deferred_empty () = !deferred = []

let reset () =
  incr materialization_epoch;
  basis := None;
  applied := ISet.empty;
  deferred := []

let already_applied rev = ISet.mem rev !applied

(* canon rows replace a block's fields wholesale, so two apply arms (the
   op-response drain and the broadcast fold) running concurrently can let
   an older rev's apply finish last and publish its stale canon over a
   newer title. The already-applied check happens before async enrichment,
   so it cannot dedupe that race — serialize every apply instead. *)
(* [None] until the first arm — a [Ui_task.resolve ()] seed would run
   at module init, before any runtime installs the scheduler *)
let apply_queue : unit Ui_task.t option ref = ref None

let with_apply_queue (f : unit -> 'a Ui_task.t) : 'a Ui_task.t =
  let p =
    match !apply_queue with
    | Some q -> Ui_task.bind q (fun () -> f ())
    | None -> f ()
  in
  (* the queued successor must resolve on EITHER outcome — a bind-only
     tail stays rejected after the first failed apply and every later
     enqueue binds onto that rejection and never runs *)
  apply_queue :=
    Some
      (Ui_task.catch
         (Ui_task.bind p (fun _ -> Ui_task.resolve ()))
         (fun _ -> Ui_task.resolve ()));
  p


let note_applied rev =
  applied := ISet.add rev !applied;
  (* bound the set — a long session of ops would otherwise grow it *)
  if ISet.cardinal !applied > 128 then
    applied := ISet.remove (ISet.min_elt !applied) !applied;
  basis := Some rev

(* contiguous structural splice: every membership patch must build on
   the state we hold; a base-rev gap means a missed tx — the caller
   falls back to a full reload *)
let structural_ok (p : parsed) =
  SMap.for_all
    (fun _ (pt : patch) -> !basis = Some pt.base_rev)
    p.patches

(* [f] applied over [xs], keeping the original cons cells (and the whole
   list's identity) when every element maps to itself — the sharing the
   keyed reconcile depends on *)
let map_share (f : 'a -> 'a) (xs : 'a list) : 'a list =
  let rec go (rest : 'a list) : 'a list =
    match rest with
    | [] -> []
    | x :: tl ->
        let y = f x in
        let tl' = go tl in
        if y == x && tl' == tl then rest else y :: tl'
  in
  go xs

(* helpers the applier needs from the editor layer, injected so this
   module stays below outliner_ops *)
type helpers =
  { resolve : Model.block list -> Model.block list Ui_task.t
      (** batch tag title/ident resolution (Outliner_ops.resolve_block_tags) *)
  ; fill_embeds : Model.block list -> Model.block list Ui_task.t
      (** block_embed_children fetch for :block/link nodes *)
  ; merge_collapsed : SSet.t -> SSet.t -> unit
      (** (added, removed) :block/collapsed? uuids into editor state *)
  ; refresh_page_fields : Model.page -> Model.page Ui_task.t
      (** re-resolve the page entity's own fields (tag chips live on the
          page row, outside page_blocks) when its canon row changed *)
  }


(* 1-based level among siblings; top-level page children are level 1 *)
let set_level lvl (b : Model.block) : Model.block =
  if b.Model.block_level = lvl then b
  else { b with Model.block_level = lvl }

(* Canonical rows can change list membership or nesting without a child splice. *)
let rec renumber_tree ?parent (bs : Model.block list) : Model.block list =
  let bs = Model.renumber_siblings ?parent bs in
  map_share
    (fun (b : Model.block) ->
      let children' = renumber_tree ~parent:b b.Model.block_children in
      let embed' = renumber_tree b.Model.block_embed_children in
      let b =
        if children' == b.Model.block_children then b
        else { b with Model.block_children = children' }
      in
      if embed' == b.Model.block_embed_children then b
      else { b with Model.block_embed_children = embed' })
    bs

type env =
  { p : parsed
  ; idx_nodes : (string, Model.block) Hashtbl.t
  ; canon_nodes : (string, Model.block) Hashtbl.t
      (** canon wires decoded + tag/embed filled — keyed by uuid *)
  ; consumed : (string, unit) Hashtbl.t
      (** patch parents the splice actually visited — a patch left
          unconsumed means it targeted a subtree outside the model
          (embed page roots, foreign pages) and must refetch *)
  ; destinations : string SMap.t
  ; mutable failed : bool
  }

(* Keep structural children from the live tree; canonical embed children
   have already been loaded by fill_embeds and must remain authoritative. *)
let node_for ~incoming env uuid : Model.block option =
  let old =
    match Hashtbl.find_opt env.idx_nodes uuid with
    | Some _ as local -> local
    | None -> SMap.find_opt uuid incoming in
  match Hashtbl.find_opt env.canon_nodes uuid, old with
  | Some n, Some old -> Some { n with Model.block_children = old.Model.block_children }
  | (Some _ as canonical), None -> canonical
  | None, old -> old

(* upserted children must be renderable — membership patches include
   closed-value/property-created blocks that never paint *)
let renderable env uuid (n : Model.block) : bool =
  match SMap.find_opt uuid env.p.canon with
  | Some w -> Decode.renderable_child w
  | None -> (
      match n.Model.block_uuid with
      | Some _ -> true (* already on the page *)
      | None -> false)

let compare_child_key uuid_a order_a uuid_b order_b =
  let order = String.compare order_a order_b in
  if order <> 0 then order else String.compare uuid_a uuid_b

let child_uuid (block : Model.block) = Option.value block.block_uuid ~default:""
let child_order (block : Model.block) = Option.value block.block_order ~default:""

let compare_children a b =
  compare_child_key (child_uuid a) (child_order a) (child_uuid b) (child_order b)

let rec children_in_order = function
  | a :: (b :: _ as rest) -> compare_children a b <= 0 && children_in_order rest
  | _ -> true

let[@tail_mod_cons] rec merge_child_upserts kept upserts =
  match kept, upserts with
  | [], upserts -> List.map (fun (_, _, block) -> block) upserts
  | kept, [] -> kept
  | (old :: rest as kept), ((uuid, order, block) :: next as upserts) ->
      if compare_child_key (child_uuid old) (child_order old) uuid order <= 0 then
        old :: merge_child_upserts rest upserts
      else block :: merge_child_upserts kept next

let destinations p =
  SMap.fold (fun parent patch acc ->
    List.fold_left (fun acc (uuid, _) -> SMap.add uuid parent acc)
      acc patch.upsert) p.patches SMap.empty

(* An optimistic indent can pick a different parent from the committed
   move. The worker removes from the database parent, not necessarily the
   parent currently on screen. Keep a single occurrence at the destination. *)
let keep_child env parent (block : Model.block) =
  match block.block_uuid with
  | None -> true
  | Some uuid ->
      not (SSet.mem uuid env.p.deleted)
      && match SMap.find_opt uuid env.destinations with
         | None -> true
         | Some destination -> parent = destination

let splice_membership ~incoming env parent (pt : patch) cur =
  let upsert_uuids = SSet.of_list (List.map fst pt.upsert) in
  let kept =
    List.filter (fun (block : Model.block) ->
      match block.block_uuid with
      | Some uuid ->
          keep_child env parent block && not (SSet.mem uuid pt.remove
               || SSet.mem uuid upsert_uuids)
      | None -> true)
      cur
  in
  (* The worker sends the sibling order for upserts separately from their
     canonical blocks. Keep that order as the merge key. *)
  let upserts =
    pt.upsert
    |> List.stable_sort (fun (u1, o1) (u2, o2) -> compare_child_key u1 o1 u2 o2)
    |> List.filter_map (fun (uuid, order) ->
         match node_for ~incoming env uuid with
         | Some block when renderable env uuid block -> Some (uuid, order, block)
         | Some _ -> None
         | None ->
             env.failed <- true;
             None)
  in
  let kept =
    if children_in_order kept then kept else List.stable_sort compare_children kept
  in
  merge_child_upserts kept upserts

(* rebuild the children list under [parent_key] — [parent_key] is the
   parent block's uuid, or the page uuid for the top-level list *)
let rec splice_children ?(links = ISet.empty) ?(incoming = SMap.empty)
    env parent_key (cur : Model.block list) (child_level : int) : Model.block list =
  let cur =
    match parent_key with
    | None -> cur
    | Some parent ->
        match SMap.find_opt parent env.p.patches with
        | Some pt ->
            Hashtbl.replace env.consumed parent ();
            splice_membership ~incoming env parent pt cur
        | None when cur = [] || (SMap.is_empty env.destinations && SSet.is_empty env.p.deleted) -> cur
        | None ->
            let keep = keep_child env parent in
            if List.for_all keep cur then cur else List.filter keep cur
  in
  (* content update in place + recurse — map_share keeps list/node
     identity so untouched subtrees survive the rebuild *)
  map_share
    (fun (c : Model.block) ->
      let c =
        match c.Model.block_uuid with
        | Some u -> (
            match Hashtbl.find_opt env.canon_nodes u with
            | Some n when n != c ->
                (* keep the positionally-assigned index — the canon wire
                   carries none and decode defaults it to 1, so swapping
                   blindly makes every touched sibling render "1." *)
                let merged =
                  { n with
                    Model.block_children = c.Model.block_children
                  ; block_order_index = c.Model.block_order_index
                  }
                in
                (* wire records are rebuilt whole, so an unchanged block
                   still arrives as a fresh record — swapping it in breaks
                   the == cutoffs downstream (row_children, keyed rows) and
                   remounts every untouched row. Keep the old record when
                   the merge is field-identical. *)
                if merged = c then c else merged
            | _ -> c)
        | None -> c
      in
      let loop_linked, links =
        match c.Model.block_link with
        | Some id -> ISet.mem id links, ISet.add id links
        | None -> false, links
      in
      let children' =
        match c.Model.block_uuid with
        | Some u ->
            splice_children ~links ~incoming env (Some u) c.Model.block_children
              (child_level + 1)
        | None -> c.Model.block_children
      in
      (* embed children render the linked page's blocks — membership
         patches inside them key on their own real parents, so the
         splice descends with no parent_key rather than consuming this
         row's own patch a second time *)
      let embed_children' =
        if loop_linked then [] else
        (* A moved subtree can come from a different cycle. Restore only
           links allowed here, and never override a fresh canonical row. *)
        let children = match c.block_link, c.block_uuid, c.block_embed_children with
          | Some _, Some u, [] when not (SMap.is_empty env.destinations)
                                 && not (Hashtbl.mem env.canon_nodes u) ->
              (match Hashtbl.find_opt env.idx_nodes u with
               | Some source when source.block_link = c.block_link
                                  && source.block_embed_children <> [] ->
                   source.block_embed_children
               | _ ->
                   env.failed <- true;
                   [])
          | _, _, children -> children in
        splice_children ~links ~incoming env None children child_level
      in
      let c =
        if children' == c.Model.block_children then c
        else { c with Model.block_children = children' }
      in
      let c =
        if embed_children' == c.Model.block_embed_children then c
        else { c with Model.block_embed_children = embed_children' }
      in
      set_level child_level c)
    cur

(* collect uuids whose :block/collapsed? the canon wires assert, and
   uuids whose flag was retracted — merge both into editor state *)
let collapsed_sets (p : parsed) : SSet.t * SSet.t =
  SMap.fold
    (fun u w (add, rem) ->
      match Wire.get w "block/collapsed?" with
      | Some (Wire.Bool true) -> (SSet.add u add, rem)
      | _ -> (add, SSet.add u rem))
    p.canon (SSet.empty, SSet.empty)

(* page records produced by our own splices — Runtime.track tells a
   delta-committed Page_loaded (basis already noted) from a fresh
   full-fetch load (basis unknown) *)
let own_commit : Model.page option ref = ref None

let is_own_commit (page : Model.page) : bool =
  match !own_commit with
  | Some p when p == page ->
      own_commit := None;
      true
  | _ -> false

(* optimistic local commits (e.g. indent/outdent) don't change the
   materialized rev — mark them so their Page_loaded doesn't reset the
   delta basis/applied/deferred state the next splice relies on *)
let mark_own_commit (page : Model.page) = own_commit := Some page

(* the broadcast echo of a tx we already spliced via the op response —
   callers use this to skip a redundant refresh pass *)
let delta_already_applied (delta : Wire.t) : bool =
  match delta_fields delta with Some (rev, _, _, _) -> already_applied rev | None -> false

(* uuids the delta touches (canonical rows + tombstones) — selective
   pull-cache invalidation *)
let delta_uuids (delta : Wire.t) : string list =
  match parse delta with
  | Some p ->
      SMap.fold (fun u _ acc -> u :: acc) p.canon
        (SSet.fold (fun u acc -> u :: acc) p.deleted [])
  | None -> []

(* the delta's affected-keys — sync subs intersect these with their
   resource watches to skip refetches the tx couldn't change *)
let delta_affected (delta : Wire.t) : Wire.t list =
  match delta_fields delta, Wire.get delta "affected-keys" with
  | Some _, Some keys -> Wire.elems keys
  | _ -> []

(* a refetched tree already contains every received delta's effects —
   marking the failed batch's revs applied after a refetch seeds the
   basis so the NEXT broadcast splices instead of refetching again
   (self-heals in one refetch instead of being stuck on the slow path) *)
let note_applied_of_delta (delta : Wire.t) =
  match delta_fields delta with Some (rev, _, _, _) -> note_applied rev | None -> ()

(* Publishing a fresh tree resets the delta history. The refetch includes
   both this batch and any newer local write that prompted the refetch. *)
let publish_refetch deltas publish =
  let previous = !basis in
  publish ();
  List.iter note_applied_of_delta deltas;
  if previous > !basis then Option.iter note_applied previous

(* does the delta touch this page's tree: a membership patch keys the
   page uuid (top-level children list) or any canon/deleted/patch uuid
   lives inside the block tree *)
let delta_touches_parsed (p : parsed) (page : Model.page) : bool =
  let rec block_touches (b : Model.block) =
    (match b.Model.block_uuid with
     | Some u ->
         SMap.mem u p.canon || SSet.mem u p.deleted
         || SMap.mem u p.patches
     | None -> false)
    || List.exists block_touches b.Model.block_children
    || List.exists block_touches b.Model.block_embed_children
  in
  (match page.Model.page_uuid with
   | Some pu ->
       (* a canon/deleted row keyed by the page entity's own uuid is a
          page-level change — rename, delete, tag drop. Missing it made
          those deltas read as Unchanged and the rename/delete never
          reached the UI *)
       SMap.mem pu p.patches || SMap.mem pu p.canon
       || SSet.mem pu p.deleted
   | None -> false)
  || List.exists block_touches page.Model.page_blocks

let delta_touches (delta : Wire.t) (page : Model.page) : bool =
  match parse delta with
  | Some p -> delta_touches_parsed p page
  | None -> false

(* every uuid a delta addresses — canon rows + tombstones + membership
   patch parents: the owner-detection key set for multi-page views
   (journals), where the page holding the touched tree must be found
   before splicing *)
let delta_keys (delta : Wire.t) : string list =
  match parse delta with
  | Some p ->
      SMap.fold (fun u _ acc -> u :: acc) p.canon
        (SMap.fold (fun u _ acc -> u :: acc) p.patches
           (SSet.fold (fun u acc -> u :: acc) p.deleted []))
  | None -> []

(* Combine adjacent root insert acknowledgements with independent children.
   The normal splice still applies the resulting membership and canonical rows. *)
let coalesce_root_insertions ~is_root deltas =
  let insertion root previous seen parsed =
    match parsed with
    | Some p when not (already_applied p.rev)
                  && SSet.is_empty p.deleted && SMap.cardinal p.canon = 2 ->
        (match SMap.bindings p.patches with
         | [parent, {base_rev; remove; upsert=[uuid, order]}]
           when is_root parent && (root = None || root = Some parent)
                && (previous = None || previous = Some base_rev)
                && p.rev > base_rev && SSet.is_empty remove
                && not (SSet.mem uuid seen) ->
             (match SMap.find_opt uuid p.canon, SMap.find_opt parent p.canon with
              | Some canon, Some _ when uuid <> parent && Decode.renderable_child canon ->
                  let block = Decode.block_of_wire canon in
                  if block.Model.block_order = Some order && block.block_link = None
                     && block.block_children = [] && not block.block_is_page
                  then Some (parent, uuid, order, base_rev, p)
                  else None
              | _ -> None)
         | _ -> None)
    | _ -> None in
  let rec collect root first_base last_rev seen canon upserts revs = function
    | [] ->
        let revs = List.rev revs in
        let entries = List.rev_map (fun (uuid, order) ->
          Wire.Array [Wire.Uuid uuid; Wire.String order]) upserts in
        let wire = Wire.Map
          [ Wire.kw "rev", Wire.Int last_rev
          ; Wire.kw "blocks", Wire.Map (SMap.bindings canon |> List.map (fun (uuid, block) -> Wire.Uuid uuid, block))
          ; Wire.kw "deleted", Wire.Map []
          ; Wire.kw "children", Wire.Map [Wire.Uuid root, Wire.Map
              [ Wire.kw "base-rev", Wire.Int first_base
              ; Wire.kw "remove", Wire.Array []
              ; Wire.kw "upsert", Wire.Array entries ]] ] in
        Some (wire, revs)
    | d :: remaining ->
        (match parse d with
         | Some p when p.rev = last_rev ->
             (* The request reply can repeat the final deferred broadcast. *)
             collect root first_base last_rev seen canon upserts revs remaining
         | parsed ->
           match insertion (Some root) (Some last_rev) seen parsed with
           | Some (_, uuid, order, _, p) ->
             let canon = SMap.fold SMap.add p.canon canon in
             collect root first_base p.rev (SSet.add uuid seen) canon
               ((uuid, order) :: upserts) (p.rev :: revs) remaining
         | None -> None) in
  match deltas with
  | d :: (_ :: _ as rest) ->
      (match insertion None None SSet.empty (parse d) with
       | Some (root, uuid, order, first_base, p) ->
           collect root first_base p.rev (SSet.singleton uuid) p.canon
             [uuid, order] [p.rev] rest
       | None -> None)
  | _ -> None

(* apply [delta] to [page]:
   [Unchanged] — delta already applied or irrelevant to this tree (the
   caller must not publish, refetch, or refresh anything);
   [Applied p'] — merged in place, untouched subtrees keep identity;
   [Failed] — relevant but unspliceable: refetch only this page/day.
   [~strict] (broadcast path) requires every membership patch to be
   contiguous with our materialized rev; the op-response path passes
   ~strict:false — its patches are absolute set-ops from a tx we just
   ran, and a non-contiguous base self-heals through the next broadcast *)
let materialize_page ?(incoming = SMap.empty) ~strict ~epoch (h : helpers) (page : Model.page) (p : parsed) =
  if epoch <> !materialization_epoch || already_applied p.rev then Ui_task.resolve Unchanged
  else if not (delta_touches_parsed p page) then
    Ui_task.resolve Unchanged
  else if strict && Option.exists (fun rev -> p.rev < rev) !basis then
    (* After a reload, a local write can land before an older, unseen
       broadcast. Its full rows would rewind the write, and dropping it
       could lose edits to other rows. Refetch the touched page instead. *)
    Ui_task.resolve Failed
  else if strict && !basis <> None && not (structural_ok p) then
    (* [basis] is unset only right after a full fetch, which
       already contains every committed tx — trust it and let the
       fold seed the rev via note_applied. Gating here would send
       the first structural broadcast after ANY load to a whole-page
       refetch (the refetch publishes through Page_loaded, which
       resets basis again, so it could never self-heal). A dropped
       intermediate broadcast is the only residual risk and is
       still caught by the per-delta already_applied checks on
       later folds. *)
    Ui_task.resolve Failed
  else
    (* decode + enrich the canonical rows up front — tag titles and
       embed children need worker roundtrips *)
    let canon_list = SMap.bindings p.canon in
    let decoded =
      List.map
        (fun (u, w) -> (u, Decode.block_of_wire w))
        canon_list
    in
    let* filled =
      h.resolve (List.map snd decoded)
    in
    let* filled = h.fill_embeds filled in
    if epoch <> !materialization_epoch || already_applied p.rev then
      Ui_task.resolve Unchanged
    else
    let canon_nodes = Hashtbl.create (List.length filled) in
    List.iter2
      (fun (u, _) n -> Hashtbl.replace canon_nodes u n)
      decoded filled;
    (* Index membership parents and upserts. Keep the route UUID too,
       since a zoomed block can also appear in the tree. *)
    let roots = Option.fold ~none:SSet.empty ~some:SSet.singleton page.Model.page_uuid in
    let indexed_uuids =
      SMap.fold (fun parent patch needed ->
        List.fold_left (fun needed (uuid, _) -> SSet.add uuid needed)
          (SSet.add parent needed) patch.upsert) p.patches roots in
    let moves = destinations p in
    let index_embeds = not (SMap.is_empty moves) in
    let idx_nodes = Hashtbl.create (SSet.cardinal indexed_uuids) in
    let structural_uuids = Hashtbl.create (SSet.cardinal indexed_uuids) in
    (* Keep the structural source for membership changes. Embedded
       copies can truncate different links, so also index each expanded
       host for use when the destination no longer closes its cycle. *)
    let rec idx ~in_embed (b : Model.block) =
      (match b.block_uuid with
       | Some u when SSet.mem u indexed_uuids || (index_embeds && b.block_embed_children <> []) ->
           if not in_embed then begin
             Hashtbl.replace structural_uuids u ();
             Hashtbl.replace idx_nodes u b
           end else if not (Hashtbl.mem structural_uuids u) then
             (match b.block_link, b.block_embed_children with
              | Some _, [] when Hashtbl.mem idx_nodes u -> ()
              | _ -> Hashtbl.replace idx_nodes u b)
       | _ -> ());
      List.iter (idx ~in_embed) b.Model.block_children;
      List.iter (idx ~in_embed:true) b.Model.block_embed_children
    in
    List.iter (idx ~in_embed:false) page.Model.page_blocks;
    let env =
      { p; idx_nodes; canon_nodes; destinations = moves; consumed = Hashtbl.create 16
      ; failed = false
      }
    in
    (* a membership patch keyed by the page entity's uuid targets the
       top-level list — except under block zoom, where page_uuid IS
       the zoomed block (its children get patched, not the root row) *)
    let root_key =
      match page.Model.page_uuid with
      | Some u when not (Hashtbl.mem idx_nodes u) -> Some u
      | _ -> None
    in
    let top =
      let links = Option.fold ~none:ISet.empty ~some:ISet.singleton page.Model.page_db_id in
      renumber_tree
        (splice_children ~links ~incoming env root_key page.Model.page_blocks 1)
    in
    (* a patch whose parent is not in this tree is foreign (a
       cross-page move's other end, another route's children) — not
       a failure: the splice is complete for this page. It only
       fails when a patch targeted a node this tree has but never
       visited *)
    let unconsumed =
      SMap.exists
        (fun k _ ->
          Hashtbl.mem idx_nodes k
          && not (Hashtbl.mem env.consumed k))
        p.patches
    in
    (* A moved row's canonical wire omits unchanged descendants. If the
       source is outside the loaded trees, refetch the destination rather
       than publishing the row as a leaf. *)
    let missing_subtree =
      SMap.exists (fun _ patch ->
        SSet.exists (fun uuid ->
          match SMap.find_opt uuid env.destinations with
          | Some parent when Hashtbl.mem env.consumed parent ->
              not (Hashtbl.mem idx_nodes uuid || SMap.mem uuid incoming)
              && Option.fold ~none:false ~some:Decode.renderable_child (SMap.find_opt uuid p.canon)
          | _ -> false) patch.remove) p.patches
    in
    if env.failed || unconsumed || missing_subtree then Ui_task.resolve Failed
    else
      let page' = { page with Model.page_blocks = top } in
      let* page' =
        match page.Model.page_uuid with
        | Some u when SMap.mem u p.canon ->
            h.refresh_page_fields page'
        | _ -> Ui_task.resolve page'
      in
      (* the page entity's own canon row carries its scalar fields — a
         rename changes nothing else in the tree, so unless the title is
         copied here the republished model keeps the pre-rename title
         forever (refresh_page_fields only re-resolves tag chips) *)
      let page' =
        match page.Model.page_uuid with
        | Some u -> (
            match Hashtbl.find_opt canon_nodes u with
            | Some n
              when n.Model.block_title <> ""
                   && n.Model.block_title <> page'.Model.page_title ->
                (* journal rows carry the stored date-format title while
                   the model holds the user-format display title — and
                   journals are never renamed, so only non-journal pages
                   adopt the canon title *)
                if page'.Model.page_journal_day = None then
                  { page' with Model.page_title = n.Model.block_title; page_navigation_title = None }
                else page'
            | _ -> page')
        | None -> page'
      in
      let visible = Model.page_outliner_blocks page' page'.Model.page_blocks in
      (* Canonical rows and membership patches describe the stored tree,
         while Library publishes only its page rows. Reapply that view
         projection after every incremental splice — including undo — so
         restored ordinary blocks cannot leak back into the route. *)
      let visible =
        if page'.Model.page_is_library then Decode.pages_only visible
        else visible
      in
      let page' = if visible == page'.Model.page_blocks then page'
        else {page' with Model.page_blocks=renumber_tree visible} in
      if epoch <> !materialization_epoch || already_applied p.rev then
        Ui_task.resolve Unchanged
      else Ui_task.resolve (Applied page')

let record_delta (h : helpers) (p : parsed) =
  let add_c, rem_c = collapsed_sets p in
  if not (SSet.is_empty add_c && SSet.is_empty rem_c) then
    h.merge_collapsed add_c rem_c;
  note_applied p.rev

let apply_to_page ?(strict = true) h page delta =
  match parse delta with
  | None -> Ui_task.resolve Failed
  | Some p ->
      let epoch = !materialization_epoch in
      let* applied = materialize_page ~strict ~epoch h page p in
      if epoch <> !materialization_epoch || already_applied p.rev then
        Ui_task.resolve Unchanged
      else (
      (match applied with
       | Applied page' ->
           record_delta h p;
           mark_own_commit page'
       | Unchanged | Failed -> ());
      Ui_task.resolve applied)

(* A canonical upsert can omit unchanged child lists. Find the old
   occurrence under the parent that removed it, before materializing
   either journal. This lookup is only used for membership upserts. *)
let incoming_subtrees p pages =
  if SMap.cardinal p.patches < 2 then SMap.empty
  else
    let upserts = SMap.fold (fun _ patch acc ->
      List.fold_left (fun acc (uuid, _) -> SSet.add uuid acc) acc patch.upsert)
      p.patches SSet.empty in
    let sources = SMap.filter_map (fun _ patch ->
      let removed = SSet.inter patch.remove upserts in
      if SSet.is_empty removed then None else Some removed) p.patches in
    if SMap.is_empty sources then SMap.empty
    else
      let rec collect acc parent blocks =
        let removed = Option.bind parent (fun uuid -> SMap.find_opt uuid sources) in
        List.fold_left (fun acc (block : Model.block) ->
          let acc = match removed, block.block_uuid with
            | Some removed, Some uuid when SSet.mem uuid removed -> SMap.add uuid block acc
            | _ -> acc in
          collect acc block.block_uuid block.block_children)
          acc blocks in
      List.fold_left (fun acc ((page : Model.page), _) ->
        collect acc page.page_uuid page.page_blocks)
        SMap.empty pages

(* A renderer delta can move a block between loaded journals. Materialize
   every touched day before recording its shared revision. *)
let apply_journal_batch ~strict pages delta =
  let epoch = !materialization_epoch in
  match parse delta with
  | None -> Ui_task.resolve Failed
  | Some p when not (already_applied p.rev) ->
      let incoming = match pages with
        | _ :: _ :: _ -> incoming_subtrees p pages
        | _ -> SMap.empty in
      let rec go acc updated = function
        | _ when epoch <> !materialization_epoch || already_applied p.rev -> Ui_task.resolve Unchanged
        | [] ->
            (match updated with
             | None -> Ui_task.resolve Unchanged
             | Some h ->
                 record_delta h p;
                 Ui_task.resolve (Applied (List.rev acc)))
        | (page, h) :: rest ->
            let* applied = materialize_page ~incoming ~strict ~epoch h page p in
            (match applied with
             | Applied page' -> go (page' :: acc) (Some h) rest
             | Unchanged -> go (page :: acc) updated rest
             | Failed -> Ui_task.resolve Failed)
      in
      go [] None pages
  | Some _ -> Ui_task.resolve Unchanged

let apply_to_journals ?(strict = true) mk_helpers journals delta =
  let pages = List.map (fun page -> page, mk_helpers page) journals in
  apply_journal_batch ~strict pages delta
