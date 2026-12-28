(ns frontend.handler.editor-leave-test
  "Ways out of the editor that save the block being edited and leave once
  that save has landed (Esc, a click outside, following a link, zooming),
  while the save is on its way and the editor still open; and a click into
  another block mid-IME-composition, which saves the block once it ends,
  and goes no further should blocks have been selected meanwhile.
  Esc's select, once its save has landed, is left out should the user have
  moved on meanwhile: the editor, still in that edit, leaves it then"
  (:require [cljs.test :refer [is]]
            [frontend.db :as db]
            [frontend.handler.editor :as editor]
            [frontend.handler.route :as route-handler]
            [frontend.state :as state]
            [frontend.test.helper :include-macros true :refer [deftest-async]]
            [logseq.shui.dialog.core :as shui-dialog]
            [promesa.core :as p]))

(defonce ^:private *session
  ;; which edit, across the tests: an edit of one test is never another's
  (atom 0))

(def ^:private zoomed-in
  "The block a zoom-out leaves, and its parent block"
  {:block (random-uuid) :parent (random-uuid)})

(defn- with-editor
  "Calls `f` with a fake editor, each save of a block returning the next of
  the promises `saves`. `f` gets `:edit!` (an edit of block id begins, its
  text the id), `:type!` (text typed at the end), `:editing` (the block
  edited, or nil), `:did` (what was done so far: `[:save id]`,
  `[:select id]`, `[:clear]`, `[:follow page]`, `[:redirect id]`),
  `:saved` (the editor's text at each save) and `:leave!` (calls a way
  out). As the editor's, a save does
  nothing while an IME composition is in progress
  (`state/set-editor-in-composition!`) or a menu open
  (`state/set-editor-action!`). Like the user's keys, each of `:edit!`,
  `:type!` and `:leave!` is a task of its own: it returns a promise of the
  next one."
  [saves f]
  (state/clear-editor-action!)
  (state/set-editor-in-composition! false)
  (let [*edit (atom nil)
        *saves (atom saves)
        *did (atom [])
        *saved (atom [])
        input #js {:value ""}]
    (p/with-redefs [state/editing? #(some? @*edit)
                    state/get-edit-block #(when-let [id @*edit] {:block/uuid id})
                    state/get-edit-session #(deref *session)
                    state/get-input #(when @*edit input)
                    editor/save-current-block! (fn [& _]
                                                 (when-not (or (state/editor-in-composition?)
                                                               (state/get-editor-action))
                                                   (swap! *did conj [:save @*edit])
                                                   (swap! *saved conj (.-value input))
                                                   (let [save (first @*saves)]
                                                     (swap! *saves rest)
                                                     save)))
                    editor/editing-block-node #(some-> @*edit (as-> id #js {:id id}))
                    state/exit-editing-and-set-selected-blocks! (fn [selected & _]
                                                                  (reset! *edit nil)
                                                                  (swap! *did conj [:select (.-id (first selected))]))
                    state/clear-edit! (fn [& _]
                                        (reset! *edit nil)
                                        (swap! *did conj [:clear]))
                    editor/get-nearest-page-or-url (constantly "gamma")
                    editor/<follow-page-link! (fn [page]
                                                (reset! *edit nil)
                                                (swap! *did conj [:follow page]))
                    db/entity (fn [& args]
                                (let [[_ id] (last args)]
                                  {:block/uuid id}))
                    state/set-editing-block-id! (constantly nil)
                    state/get-current-page #(str (:block zoomed-in))
                    db/get-block-parent (fn [_] {:block/uuid (:parent zoomed-in)})
                    route-handler/redirect-to-page! (fn [id]
                                                      (swap! *did conj [:redirect id]))]
      (f {:edit! (fn [id]
                   (swap! *session inc)
                   (reset! *edit id)
                   (set! (.-value input) id)
                   ;; as an edit begun does
                   (swap! (:editor/session @state/state) inc)
                   (p/delay 0))
          :type! (fn [text]
                   (set! (.-value input) (str (.-value input) text))
                   (p/delay 0))
          :leave! (fn [f]
                    (f)
                    (p/delay 0))
          :editing #(deref *edit)
          :did #(deref *did)
          :saved #(deref *saved)}))))

(defn- editor-clear!
  []
  (state/clear-editor-action!)
  (state/set-editor-in-composition! false))

(defn- select!
  "The blocks of ids `ids` selected (as Ctrl/Cmd+click selects them), none
   without ids"
  [& ids]
  (reset! (:selection/blocks @state/state)
          (when (seq ids)
            (mapv (fn [id] #js {:getAttribute (fn [_] id)}) ids))))

(defn- waiting-on-the-editor?
  "Whether a way out still waits for the editor to be able to save its
   text: for the composition to end, the menu to close, or the edit to end."
  []
  (boolean
   (some (fn [r] (some #(and (vector? %) (= ::editor/text-saveable (first %)))
                       (keys (.-watches ^cljs.core/Atom r))))
         [state/state (:editor/action @state/state)
          (:editor/editing? @state/state) (:editor/session @state/state)])))

(deftest-async esc-saves-text-typed-while-its-save-is-on-its-way-before-leaving
  (p/do!
   (let [save (p/deferred)
         save-typed (p/deferred)]
     (with-editor
       [save save-typed]
       (fn [{:keys [edit! type! leave! did saved editing]}]
         (p/do!
          (edit! "b3")
          (type! " edited")
          (leave! #(editor/escape-editing {:select? true}))
          (type! "fresh")
          (p/resolve! save true)
          (p/delay 0)
          (is (= [[:save "b3"] [:save "b3"]] (did))
              "the save landed, the editor with text typed since: that's saved, the editor not left")
          (is (= ["b3 edited" "b3 editedfresh"] (saved)) "the text typed is in the second save")
          (is (= "b3" (editing)) "b3 is still edited")
          (p/resolve! save-typed true)
          (p/delay 0)
          (is (= [[:save "b3"] [:save "b3"] [:select "b3"]] (did))
              "once the text typed is saved, Esc leaves the editor and selects the block")))))
   ;; a click outside the editor
   (let [save (p/deferred)
         save-typed (p/deferred)
         save-typed-more (p/deferred)]
     (with-editor
       [save save-typed save-typed-more]
       (fn [{:keys [edit! type! leave! did saved editing]}]
         (p/do!
          (edit! "b3")
          (type! " edited")
          (leave! #(editor/escape-editing {:select? false}))
          (type! "fresh")
          (p/resolve! save true)
          (p/delay 0)
          (type! " more")
          (p/resolve! save-typed true)
          (p/delay 0)
          (is (= ["b3 edited" "b3 editedfresh" "b3 editedfresh more"] (saved))
              "text typed while the text typed before is saved is saved in turn")
          (is (= "b3" (editing)) "b3 is still edited")
          (p/resolve! save-typed-more true)
          (p/delay 0)
          (is (= [[:save "b3"] [:save "b3"] [:save "b3"] [:clear]] (did))
              "once all the text typed is saved, the editor is left")))))))

(deftest-async esc-with-nothing-typed-while-its-save-is-on-its-way-leaves-once-it-lands
  (let [save (p/deferred)]
    (with-editor
      [save]
      (fn [{:keys [edit! type! leave! did]}]
        (p/do!
         (edit! "b3")
         (type! " edited")
         (leave! #(editor/escape-editing {:select? true}))
         (is (= [[:save "b3"]] (did)) "the editor waits for the save")
         (p/resolve! save true)
         (p/delay 0)
         (is (= [[:save "b3"] [:select "b3"]] (did))
             "once the save lands, the editor is left, the block selected: no other save"))))))

(deftest-async esc-waits-for-a-menu-or-a-composition-begun-while-its-save-is-on-its-way
  (p/do!
   (let [save (p/deferred)
         save-typed (p/deferred)]
     (with-editor
       [save save-typed]
       (fn [{:keys [edit! type! leave! did saved editing]}]
         (p/do!
          (edit! "b3")
          (type! " edited")
          (leave! #(editor/escape-editing {:select? true}))
          ;; "#" opens the tag menu
          (type! " #ta")
          (state/set-editor-action! :page-search-hashtag)
          (p/resolve! save true)
          (p/delay 10)
          (is (= [[:save "b3"]] (did))
              "the save landed, the menu open: nothing saved from it, the editor not left")
          (is (= "b3" (editing)) "b3 is still edited")
          (is (waiting-on-the-editor?) "Esc waits for the menu to close")
          ;; a choice in the menu: it closes the menu, then puts its text in
          ;; once its own promises are done
          (state/clear-editor-action!)
          (p/then (p/resolved nil) #(type! "sk "))
          (p/delay 10)
          (is (= ["b3 edited" "b3 edited #task "] (saved))
              "the text saved is the choice's, not what the menu had before it")
          (p/resolve! save-typed true)
          (p/delay 0)
          (is (= [[:save "b3"] [:save "b3"] [:select "b3"]] (did)) "then Esc leaves the editor")
          (is (not (waiting-on-the-editor?)) "nothing left waiting")))))
   (let [save (p/deferred)
         save-typed (p/deferred)]
     (with-editor
       [save save-typed]
       (fn [{:keys [edit! type! leave! did saved editing]}]
         (p/do!
          (edit! "b3")
          (type! " edited")
          (leave! #(editor/escape-editing {:select? false}))
          (type! " fresh")
          (state/set-editor-in-composition! true)
          (type! "你")
          (p/resolve! save true)
          (p/delay 10)
          (is (= [[:save "b3"]] (did))
              "the save landed mid-composition: nothing saved during it, the editor not left")
          (is (= "b3" (editing)) "b3 is still edited")
          ;; the composition commits
          (state/set-editor-in-composition! false)
          (type! "好")
          (p/delay 10)
          (is (= ["b3 edited" "b3 edited fresh你好"] (saved)) "once committed, the text typed is saved")
          (p/resolve! save-typed true)
          (p/delay 0)
          (is (= [[:save "b3"] [:save "b3"] [:clear]] (did)) "then the editor is left")))))
   (editor-clear!)))

(deftest-async a-menu-left-open-while-esc-waits-holds-nothing
  (p/do!
   (let [save (p/deferred)]
     (with-editor
       [save]
       (fn [{:keys [edit! type! leave! did editing]}]
         (p/do!
          (edit! "b3")
          (type! " edited")
          (leave! #(editor/escape-editing {:select? true}))
          (type! " #ta")
          (state/set-editor-action! :page-search-hashtag)
          (p/resolve! save true)
          (p/delay 50)
          (is (= [[:save "b3"]] (did)) "the menu stays open: nothing saved, the editor not left")
          (is (waiting-on-the-editor?) "Esc waits for the menu to close")
          ;; the edit ends another way, the menu never closed
          (edit! "b4")
          (p/delay 10)
          (is (not (waiting-on-the-editor?)) "once the edit is left, nothing waits on it")
          (is (= [[:save "b3"]] (did)) "Esc, for b3's edit, does nothing in b4's")
          (is (= "b4" (editing)) "b4 is edited")))))
   (editor-clear!)))

(deftest-async esc-whose-save-never-lands-holds-nothing
  ;; the db worker never answers: Esc waits for its save as ever, the editor
  ;; open and usable; nothing more waits on it, and another edit goes on
  (let [never (p/deferred)
        save-b4 (p/deferred)]
    (with-editor
      [never save-b4]
      (fn [{:keys [edit! type! leave! did editing]}]
        (p/do!
         (edit! "b3")
         (type! " edited")
         (leave! #(editor/escape-editing {:select? true}))
         (type! "fresh")
         (p/delay 50)
         (is (= [[:save "b3"]] (did)) "the save not landed: nothing more saved, the editor not left")
         (is (= "b3" (editing)) "b3 is still edited, all the text typed in it")
         (is (not (waiting-on-the-editor?)) "nothing waits on the editor")
         (edit! "b4")
         (type! " edited")
         (leave! #(editor/escape-editing {:select? true}))
         (p/resolve! save-b4 true)
         (p/delay 0)
         (is (= [[:save "b3"] [:save "b4"] [:select "b4"]] (did))
             "Esc in another edit saves and leaves it once its own save lands"))))))

(deftest-async follow-link-saves-text-typed-while-its-save-is-on-its-way-before-following
  (let [save (p/deferred)
        save-typed (p/deferred)]
    (with-editor
      [save save-typed]
      (fn [{:keys [edit! type! leave! did saved]}]
        (p/do!
         (edit! "b3")
         (type! " edited")
         (leave! #(editor/follow-link-under-cursor!))
         (type! "fresh")
         (p/resolve! save true)
         (p/delay 0)
         (is (= [[:save "b3"] [:save "b3"]] (did)) "the text typed is saved, the link not followed yet")
         (is (= ["b3 edited" "b3 editedfresh"] (saved)) "the text typed is in the second save")
         (p/resolve! save-typed true)
         (p/delay 0)
         (is (= [[:save "b3"] [:save "b3"] [:follow "gamma"]] (did))
             "once the text typed is saved, the link is followed"))))))

(deftest-async zoom-saves-text-typed-while-its-save-is-on-its-way-before-zooming
  (p/do!
   (let [save (p/deferred)
         save-typed (p/deferred)]
     (with-editor
       [save save-typed]
       (fn [{:keys [edit! type! leave! did saved]}]
         (p/do!
          (edit! "b3")
          (type! " edited")
          (leave! #(editor/zoom-in!))
          (type! "fresh")
          (p/resolve! save true)
          (p/delay 0)
          (is (= [[:save "b3"] [:save "b3"]] (did)) "zooming in: the text typed is saved, no zoom yet")
          (is (= ["b3 edited" "b3 editedfresh"] (saved)) "the text typed is in the second save")
          (p/resolve! save-typed true)
          (p/delay 0)
          (is (= [[:save "b3"] [:save "b3"] [:redirect "b3"]] (did))
              "once the text typed is saved, the zoom in on the block")))))
   (let [save (p/deferred)
         save-typed (p/deferred)]
     (with-editor
       [save save-typed]
       (fn [{:keys [edit! type! leave! did saved]}]
         (p/do!
          (edit! "b3")
          (type! " edited")
          (leave! #(editor/zoom-out!))
          (type! "fresh")
          (p/resolve! save true)
          (p/delay 0)
          (is (= [[:save "b3"] [:save "b3"]] (did)) "zooming out: the text typed is saved, no zoom yet")
          (is (= ["b3 edited" "b3 editedfresh"] (saved)) "the text typed is in the second save")
          (p/resolve! save-typed true)
          (p/delay 0)
          (is (= [[:save "b3"] [:save "b3"] [:redirect (:parent zoomed-in)]] (did))
              "once the text typed is saved, the zoom out to the parent")))))))

;; ---------------------------------------------------------------------------
;; A click into another block, mid-IME-composition

(deftest-async a-click-into-another-block-mid-composition-saves-once-it-ends
  (p/do!
   (with-editor
     []
     (fn [{:keys [edit! type! did saved]}]
       (p/do!
        (edit! "b3")
        (type! " edited")
        (state/set-editor-in-composition! true)
        (type! "你")
        (let [click (editor/<save-to-edit-another-block!)]
          (p/do!
           (p/delay 10)
           (is (= [] (did)) "mid-composition, nothing saved: the click waits")
           (is (waiting-on-the-editor?) "the click waits for the composition to end")
           ;; the composition commits: its text in the editor, then it ends
           (type! "好")
           (state/set-editor-in-composition! false)
           (p/let [go? click]
             (is (true? go?) "once it has ended, the click goes on")
             (is (= [[:save "b3"]] (did)) "the block is saved first")
             (is (= ["b3 edited你好"] (saved)) "with the text committed")
             (is (not (waiting-on-the-editor?)) "nothing left waiting")))))))
   (editor-clear!)))

(deftest-async a-click-mid-composition-goes-no-further-once-blocks-are-selected-meanwhile
  (p/do!
   (with-editor
     []
     (fn [{:keys [edit! type! did saved editing]}]
       (p/do!
        (edit! "b3")
        (type! " edited")
        (state/set-editor-in-composition! true)
        (type! "你")
        (let [click (editor/<save-to-edit-another-block!)]
          (p/do!
           (p/delay 10)
           (is (= [] (did)) "mid-composition, nothing saved: the click waits")
           ;; a block selected meanwhile (Ctrl/Cmd+click)
           (select! (str (random-uuid)))
           (type! "好")
           (state/set-editor-in-composition! false)
           (p/let [go? click]
             (is (false? go?) "once it has ended, the click goes no further: the selection is the user's")
             (is (= [[:save "b3"]] (did)) "the block is saved all the same")
             (is (= ["b3 edited你好"] (saved)) "with the text committed")
             (is (= "b3" (editing)) "the editor is still on the block")))))))
   (select!)
   (editor-clear!)))

(deftest-async a-click-mid-composition-goes-no-further-once-blocks-are-selected-and-unselected-meanwhile
  (p/do!
   (with-editor
     []
     (fn [{:keys [edit! type! did saved editing]}]
       (p/do!
        (edit! "b3")
        (type! " edited")
        (state/set-editor-in-composition! true)
        (type! "你")
        (let [click (editor/<save-to-edit-another-block!)]
          (p/do!
           (p/delay 10)
           ;; a block selected, then unselected (Ctrl/Cmd+click twice):
           ;; none selected, as before
           (select! (str (random-uuid)))
           (select!)
           (type! "好")
           (state/set-editor-in-composition! false)
           (p/let [go? click]
             (is (false? go?) "once it has ended, the click goes no further: the user went on meanwhile")
             (is (= [[:save "b3"]] (did)) "the block is saved all the same")
             (is (= ["b3 edited你好"] (saved)) "with the text committed")
             (is (= "b3" (editing)) "the editor is still on the block")))))))
   (editor-clear!)))

(deftest-async a-click-mid-composition-goes-on-once-a-selection-of-none-is-cleared
  ;; the app clearing no selection (none, then nil) isn't the user's doing
  (p/do!
   (with-editor
     []
     (fn [{:keys [edit! type! did]}]
       (p/do!
        (edit! "b3")
        (reset! (:selection/blocks @state/state) [])
        (state/set-editor-in-composition! true)
        (type! "你")
        (let [click (editor/<save-to-edit-another-block!)]
          (p/do!
           (p/delay 10)
           (reset! (:selection/blocks @state/state) nil)
           (state/set-editor-in-composition! false)
           (p/let [go? click]
             (is (true? go?) "once it has ended, the click goes on")
             (is (= [[:save "b3"]] (did)) "the block saved first")))))))
   (editor-clear!)))

(deftest-async a-click-mid-composition-goes-on-at-once-with-no-composition
  (with-editor
    []
    (fn [{:keys [edit! type! did]}]
      (p/do!
       (edit! "b3")
       (type! " edited")
       (is (true? (editor/<save-to-edit-another-block!)) "the click goes on at once")
       (is (= [[:save "b3"]] (did)) "the block saved")))))

(deftest-async a-click-mid-composition-that-never-ends-holds-nothing
  (p/do!
   (with-editor
     []
     (fn [{:keys [edit! type! did editing]}]
       (p/do!
        (edit! "b3")
        (type! " edited")
        (state/set-editor-in-composition! true)
        (type! "你")
        (let [click (editor/<save-to-edit-another-block!)
              click' (editor/<save-to-edit-another-block!)]
          (p/do!
           (p/delay 50)
           (is (= [] (did)) "the composition goes on: nothing saved, the clicks wait")
           (is (= "b3" (editing)) "b3 is still edited")
           ;; the edit ends another way, the composition never ended
           (edit! "b4")
           (p/let [go? click
                   go'? click']
             (is (not go?) "the click doesn't go on once the edit is left")
             (is (not go'?) "nor does the other")
             (is (= [] (did)) "nothing saved from the composition")
             (is (not (waiting-on-the-editor?)) "nothing left waiting")
             (is (= "b4" (editing)) "b4 is edited")))))))
   (editor-clear!)))

(deftest-async the-latest-click-mid-composition-is-the-one-that-goes-on
  (p/do!
   (with-editor
     []
     (fn [{:keys [edit! type! did]}]
       (p/do!
        (edit! "b3")
        (state/set-editor-in-composition! true)
        (type! "你")
        (let [click (editor/<save-to-edit-another-block!)
              click' (editor/<save-to-edit-another-block!)]
          (p/do!
           (p/delay 10)
           (state/set-editor-in-composition! false)
           (p/let [go? click
                   go'? click']
             (is (not go?) "the earlier click doesn't go on")
             (is (true? go'?) "the latest one does")
             (is (= [[:save "b3"]] (did)) "the block saved once")))))))
   (editor-clear!)))

;; ---------------------------------------------------------------------------
;; Esc's select, late, once the user has moved on

(deftest-async esc-whose-save-lands-once-another-block-is-edited-selects-nothing
  (let [save (p/deferred)]
    (with-editor
      [save]
      (fn [{:keys [edit! type! leave! did editing]}]
        (p/do!
         (edit! "b3")
         (type! " edited")
         (leave! #(editor/escape-editing {:select? true}))
         ;; a click into another block, typing there
         (edit! "b4")
         (type! "fresh")
         (p/resolve! save true)
         (p/delay 0)
         (is (= [[:save "b3"]] (did)) "b3's save landed: nothing selected, b4's editor not left")
         (is (= "b4" (editing)) "b4 is still edited"))))))

(deftest-async esc-whose-save-lands-once-blocks-were-selected-and-unselected-leaves-the-editor-selecting-nothing
  (let [save (p/deferred)]
    (p/do!
     (with-editor
       [save]
       (fn [{:keys [edit! type! leave! did editing]}]
         (p/do!
          (edit! "b3")
          (type! " edited")
          (leave! #(editor/escape-editing {:select? true}))
          ;; a block selected, then unselected (Ctrl/Cmd+click twice):
          ;; none selected, as before
          (select! (str (random-uuid)))
          (select!)
          (p/resolve! save true)
          (p/delay 0)
          (is (= [[:save "b3"] [:clear]] (did))
              "the save landed, blocks (un)selected since: nothing selected, the editor left")
          (is (nil? (editing)) "no block edited"))))
     (select!))))

(deftest-async esc-whose-save-lands-once-a-selection-of-none-is-cleared-selects-the-block
  ;; the app clearing no selection (none, then nil) isn't the user's doing
  (let [save (p/deferred)]
    (with-editor
      [save]
      (fn [{:keys [edit! type! leave! did]}]
        (p/do!
         (edit! "b3")
         (reset! (:selection/blocks @state/state) [])
         (type! " edited")
         (leave! #(editor/escape-editing {:select? true}))
         (reset! (:selection/blocks @state/state) nil)
         (p/resolve! save true)
         (p/delay 0)
         (is (= [[:save "b3"] [:select "b3"]] (did))
             "the save landed: the block selected"))))))

(deftest-async esc-whose-save-lands-on-another-page-leaves-the-editor-selecting-nothing
  (let [save (p/deferred)
        route (state/get-route-match)]
    (with-editor
      [save]
      (fn [{:keys [edit! type! leave! did editing]}]
        (p/do!
         (edit! "b3")
         (type! " edited")
         (leave! #(editor/escape-editing {:select? true}))
         ;; another page
         (swap! state/state assoc :route-match {:path "/page/another"})
         (p/resolve! save true)
         (p/delay 0)
         (is (= [[:save "b3"] [:clear]] (did))
             "the save landed on another page: nothing selected, the editor, still in that edit, left")
         (is (nil? (editing)) "no block edited")
         (swap! state/state assoc :route-match route))))))

(deftest-async esc-whose-save-lands-on-another-page-saves-text-typed-meanwhile-then-leaves
  (let [save (p/deferred)
        save-typed (p/deferred)
        route (state/get-route-match)]
    (with-editor
      [save save-typed]
      (fn [{:keys [edit! type! leave! did saved editing]}]
        (p/do!
         (edit! "b3")
         (type! " edited")
         (leave! #(editor/escape-editing {:select? true}))
         (swap! state/state assoc :route-match {:path "/page/another"})
         (type! "fresh")
         (p/resolve! save true)
         (p/delay 0)
         (is (= [[:save "b3"] [:save "b3"]] (did)) "the save landed, text typed since: that's saved, the editor not left yet")
         (is (= ["b3 edited" "b3 editedfresh"] (saved)) "the text typed is in the second save")
         (is (= "b3" (editing)) "b3 is still edited")
         (p/resolve! save-typed true)
         (p/delay 0)
         (is (= [[:save "b3"] [:save "b3"] [:clear]] (did))
             "once the text typed is saved, the editor leaves that edit, selecting nothing")
         (swap! state/state assoc :route-match route))))))

(deftest-async esc-whose-save-lands-once-the-block-is-edited-anew-leaves-that-edit-alone
  (let [save (p/deferred)]
    (with-editor
      [save]
      (fn [{:keys [edit! type! leave! did editing]}]
        (p/do!
         (edit! "b3")
         (type! " edited")
         (leave! #(editor/escape-editing {:select? true}))
         ;; another block, then the same one again: an edit of its own
         (edit! "b4")
         (edit! "b3")
         (type! " again")
         (p/resolve! save true)
         (p/delay 0)
         (is (= [[:save "b3"]] (did)) "the save landed in another edit of b3: nothing selected, nothing left")
         (is (= "b3" (editing)) "b3 is still edited"))))))

(deftest-async esc-whose-save-lands-with-a-dialog-opened-leaves-the-editor-selecting-nothing
  (let [save (p/deferred)]
    (with-editor
      [save]
      (fn [{:keys [edit! type! leave! did]}]
        (p/do!
         (edit! "b3")
         (type! " edited")
         (leave! #(editor/escape-editing {:select? true}))
         ;; the search, a dialog, opened
         (shui-dialog/open! "search" {:id ::search})
         (p/resolve! save true)
         (p/delay 0)
         (is (= [[:save "b3"] [:clear]] (did))
             "the save landed with the search open: nothing selected, the editor left")
         (shui-dialog/detach-modal! ::search))))))

(deftest-async esc-whose-save-lands-after-a-dialog-opened-and-closed-leaves-the-editor-selecting-nothing
  (let [save (p/deferred)]
    (with-editor
      [save]
      (fn [{:keys [edit! type! leave! did editing]}]
        (p/do!
         (edit! "b3")
         (type! " edited")
         (leave! #(editor/escape-editing {:select? true}))
         ;; a dialog opened, then closed (by keys only: no Esc, no click)
         (shui-dialog/open! "a dialog" {:id ::closed})
         (shui-dialog/detach-modal! ::closed)
         (p/resolve! save true)
         (p/delay 0)
         (is (= [[:save "b3"] [:clear]] (did))
             "the save landed, a dialog opened since: nothing selected, the editor left")
         (is (nil? (editing)) "no block edited"))))))

(deftest-async esc-that-opens-a-dialog-itself-selects-the-block-once-its-save-lands
  ;; Cmd+K: Esc, then the search, on the same key
  (let [save (p/deferred)]
    (with-editor
      [save]
      (fn [{:keys [edit! type! leave! did]}]
        (p/do!
         (edit! "b3")
         (type! " edited")
         (leave! #(do (editor/escape-editing {:select? true :opens-dialog? true})
                      (shui-dialog/open! "search" {:id ::search})))
         (p/resolve! save true)
         (p/delay 0)
         (is (= [[:save "b3"] [:select "b3"]] (did))
             "the save landed with the Esc's own search open: the block selected")
         (shui-dialog/detach-modal! ::search))))))
