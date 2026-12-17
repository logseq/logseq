open Lui_elements

(* Query source shares the code surface but owns its own saves and shortcuts. *)
let block ~self ~lang ~native ~source_role ~on_event ?(id = "") ?(editable = true)
    ?actions ?(extra = []) code =
  Lui_elements.custom (fun context parent ->
    let instance_key = Lui_ui.owner_name context ("code-editor-" ^ self) in
    let calc = lang = "calc" in
    let editor =
      Logseq_codemirror.cm ~key:"ta" ~uuid:self ~instance_key ~lang ~id
        ~value:code ~source_role ~on_event
        ~read_only:(not editable || self = "" || Ui_services.env_publishing ()) ()
    in
    let actions = match actions with
      | Some render -> render ~instance_key ~calc
      | None -> Logseq_el.fragment []
    in
    let output =
      if calc && not (Code_mirror.calc_results_in_tree ()) then Render_calc.container_el ()
      else Logseq_el.fragment []
    in
    Lui_elements.mount context ?parent
      (row ~key:("fcb-" ^ self) ~grow:1.0
         ~style_class:"ui-fenced-code-editor"
         [ box ~key:"wrap" ~grow:1.0 ~style_class:"ls-code-editor-wrap"
             [ actions
             ; row ~key:"ec" ~grow:1.0 ~style_class:"extensions__code"
                 ([ (if (not native) && lang <> "" && not calc then
                      text ~key:"lang"
                        ~style_class:"extensions__code-lang"
                        ~value:(String.lowercase_ascii lang) []
                    else Logseq_el.fragment [])
                  ; row ~key:"ce" ~grow:1.0 ~cross:`start
                      ~style_class:
                        (if calc then "code-editor code-editor--calc" else "code-editor")
                      [ editor; output ]
                  ]
                 @ extra)
             ]
         ]))
