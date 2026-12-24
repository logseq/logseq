let prefix = "journal-task:"

let title_digest title = Digest.string title |> Digest.to_hex

let digest ~root children = prefix ^ root ^ ":" ^ children

let root_digest digest =
  match String.split_on_char ':' digest with
  | [ "journal-task"; root; _ ] -> Some root
  | _ -> None

let requests ~root = List.filter (fun uuid -> uuid <> root)

let saved_root_digest ~digest ~outline =
  match root_digest digest with
  | Some _ as result -> result
  | None ->
      Option.bind (Melange_edn_melange.of_edn_string outline |> Edn_util.as_seq)
        (fun nodes ->
          match Vec.to_list nodes with
          | [ node ] -> Option.map title_digest (Edn_util.get_string node "block/title")
          | _ -> None)
