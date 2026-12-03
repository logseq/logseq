module State = Codemirror_ml_state
module Language = Codemirror_ml_language.Language

module Catalog = Codemirror_ml_language_data_builtin.Make (struct
  type 'a t = 'a
  let return = Fun.id
  let map f value = f value
end)

module Description = Catalog.Catalog.Description

let catalog : unit Catalog.Catalog.description list = Catalog.languages ()

let languages () =
  Logseq_native_modes.names ()
  @ List.map (fun entry -> State.Utf16.to_utf8 (Description.name entry)) catalog

let built_in_language lang =
  let lang = String.trim lang in
  let name = State.Utf16.of_utf8 lang in
  let entry =
    match Description.match_language_name ~fuzzy:false catalog name with
    | Some _ as entry -> entry
    | None -> Description.match_filename catalog
        (State.Utf16.of_utf8 ("code." ^ String.lowercase_ascii lang))
  in
  match Option.map Description.load entry with
  | Some (Ok support) -> Some (Language.Support.language support)
  | _ -> None

let find lang =
  match Logseq_native_modes.find lang with
  | Some _ as language -> language
  | None -> built_in_language lang
