type group = {
  page_title : string;
  page_uuid : string option;
  page_id : int option;
  blocks : Model.block list;
}
val view : Model.page -> Lui_elements.t
