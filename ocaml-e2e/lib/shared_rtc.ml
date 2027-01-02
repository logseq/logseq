(** Multi-client RTC scenarios written against semantic clients.

    These scenarios own sync behavior only: offline queueing, reconnect,
    convergence, and graph equality.  Product mechanics already covered by
    the single-client shared suite should not be duplicated here. *)

open Fest.Promise

type client =
  { driver : E2e_driver.t
  ; with_driver : 'a. (E2e_driver.t -> 'a Js.Promise.t) -> 'a Js.Promise.t
  ; rtc_stop : unit -> unit Js.Promise.t
  ; rtc_start : unit -> unit Js.Promise.t
  ; wait_rtc_idle : unit -> unit Js.Promise.t
  }

let with_driver client f = client.with_driver f

let new_page client = with_driver client (fun driver -> driver.E2e_driver.new_page ())
let current_page_name client =
  with_driver client (fun driver -> driver.E2e_driver.current_page_name ())
let new_blocks client texts =
  with_driver client (fun driver -> driver.E2e_driver.new_blocks texts)
let exit_edit client = with_driver client (fun driver -> driver.E2e_driver.exit_edit ())
let open_block client text =
  with_driver client (fun driver -> driver.E2e_driver.open_block ~block_text:text)
let press_key client key =
  with_driver client (fun driver -> driver.E2e_driver.press_key key)
let input_text client text =
  with_driver client (fun driver -> driver.E2e_driver.input_text text)
let search_open client text =
  with_driver client (fun driver -> driver.E2e_driver.search_open text)
let blocks_tree client = with_driver client (fun driver -> driver.E2e_driver.blocks_tree ())
let open_last_block client = with_driver client (fun driver -> driver.E2e_driver.open_last_block ())

let rec tree_has_text text nodes =
  let contains haystack needle =
    let lh = String.length haystack and ln = String.length needle in
    let rec loop i = i + ln <= lh && (String.sub haystack i ln = needle || loop (i + 1)) in
    ln = 0 || loop 0
  in
  List.exists
    (fun (node : E2e_driver.block_node) -> contains node.content text || tree_has_text text node.children)
    nodes



let wait_block_text ?(timeout_ms = 30_000.) client text =
  let deadline = Js.Date.now () +. timeout_ms in
  let rec poll () =
    let* tree = blocks_tree client in
    if tree_has_text text tree then Js.Promise.resolve ()
    else if Js.Date.now () >= deadline then
      Js.Exn.raiseError ("Timed out waiting for synced block " ^ text)
    else
      let* () = with_driver client (fun driver -> driver.E2e_driver.wait_ms 100.) in
      poll ()
  in
  poll ()

let expect_same_trees client1 client2 =
  let* tree1 = blocks_tree client1 in
  let* tree2 = blocks_tree client2 in
  Fest.equal (E2e_driver.equal_tree tree1 tree2) true Fest.expect;
  Js.Promise.resolve ()

(** Offline edits stay local while sync is stopped, upload after reconnect,
    and converge on the second client. *)
let offline_reconnect client1 client2 =
  let* () = new_page client1 in
  let* page_name = current_page_name client1 in
  let suffix = Const.text (Util.random_uuid ()) in
  let online = "rtc shared online baseline " ^ suffix in
  let offline = "rtc shared offline reconnect " ^ suffix in
  let* () = new_blocks client1 [ online ] in
  let* () = exit_edit client1 in
  let* () = client1.wait_rtc_idle () in
  let* () = search_open client2 page_name in
  let* () = wait_block_text client2 online in

  let* () = client1.rtc_stop () in
  let* () = open_block client1 online in
  let* () = press_key client1 "End" in
  let* () = press_key client1 "Enter" in
  let* () = input_text client1 offline in
  let* () = exit_edit client1 in
  let* () = client1.rtc_start () in
  let* () = client1.wait_rtc_idle () in
  let* () = client2.wait_rtc_idle () in
  wait_block_text client2 offline

(** Independent concurrent edits made while both clients are offline
    converge after both sides reconnect. *)
let concurrent_offline_converges client1 client2 =
  let* () = new_page client1 in
  let* page_name = current_page_name client1 in
  let suffix = Const.text (Util.random_uuid ()) in
  let left_base = "rtc shared concurrent left base " ^ suffix in
  let right_base = "rtc shared concurrent right base " ^ suffix in
  let left = left_base ^ " offline left" in
  let right = right_base ^ " offline right" in
  let* () = new_blocks client1 [ left_base; right_base ] in
  let* () = exit_edit client1 in
  let* () = client1.wait_rtc_idle () in
  let* () = search_open client2 page_name in
  let* () = wait_block_text client2 right_base in

  let* () = client1.rtc_stop () in
  let* () = client2.rtc_stop () in
  let* () = open_block client1 left_base in
  let* () = input_text client1 " offline left" in
  let* () = exit_edit client1 in
  let* () = open_block client2 right_base in
  let* () = input_text client2 " offline right" in
  let* () = exit_edit client2 in
  let* () = client1.rtc_start () in
  let* () = client2.rtc_start () in
  let* () = client1.wait_rtc_idle () in
  let* () = client2.wait_rtc_idle () in
  let* () = wait_block_text client1 right in
  let* () = wait_block_text client2 left in
  let* () = wait_block_text client2 right in
  expect_same_trees client1 client2
