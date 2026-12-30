module U = Unicode_samples

module S = Workspace_sdk

let check ok message = if not ok then failwith message

let contributions first second =
  let open Workspace_providers in
  let invoke () = S.Tab.badge ~id:3 ~index:0 ~active:true ~paired:false ~closable:true in
  let badge value _ = Some (Json.Object ["badge", String value]) in
  let remove_a = Tab.install "first/badge" (badge first) in
  let remove_b = Tab.install "second/badge" (badge second) in
  let select id = (Option.get (Tab.contribution id)).select () in
  check (invoke () = Some second) "latest tab provider";
  select "first";
  check (invoke () = Some first) "explicit provider selection";
  select "first";
  check (invoke () = None) "reset tab badge to built-in";
  select "second";
  remove_b ();
  check (invoke () = Some first) "provider fallback after unload";
  let attempts = ref 0 in
  let remove_bad = Tab.install "broken/badge" (fun _ ->
    incr attempts; if !attempts = 1 then None else badge "fixed" ()) in
  check (invoke () = Some first && invoke () = Some first && !attempts = 1) "failed slot must stay inactive";
  check ((Option.get (Tab.contribution "broken")).status = Rejected "badge") "missing slot error";
  select "broken";
  check (invoke () = Some "fixed") "slot retry";
  remove_bad (); remove_a ();
  check (invoke () = None && Tab.contribution "broken" = None) "unload must clear status";
  let actions = ["again"; "hard"; "good"; "easy"] in
  let present order _ = Some (Json.Object [
    "ratings", Array (Array.of_list (List.map (fun name -> Json.String name) order));
    "showIntervals", Bool true]) in
  let reversed = List.rev actions in
  let remove = Answer_footer.install "study/ratings" (present reversed) in
  let run show_due = S.Answer_footer.presentation ~actions ~show_due in
  check (run false = (reversed, false) && run true = (reversed, true)) "preserve split interval policy";
  let invalid = Answer_footer.install "invalid/ratings" (present ["easy"; "easy"]) in
  check (run true = (reversed, true)) "invalid rating order must fall back";
  invalid (); remove ();
  check (run true = (actions, true)) "restore native controls"

let () =
  contributions "A" "B";
  contributions U.rare_nfd U.woman_technologist_medium
