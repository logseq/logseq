(ns frontend.handler.editor-select-test
  "Shift+Up and Shift+Down from the editor, while the save of the block they
  select is on its way"
  (:require [cljs.test :refer [is]]
            [frontend.handler.editor :as editor]
            [frontend.state :as state]
            [frontend.test.helper :include-macros true :refer [deftest-async]]
            [frontend.util :as util]
            [frontend.util.cursor :as cursor]
            [promesa.core :as p]))

(defonce ^:private *session
  ;; which edit, across the tests: an edit of one test is never another's
  (atom 0))

(def ^:private blocks
  (into {} (map (fn [id] [id #js {:id id}])) ["b1" "b2" "b3" "b4"]))

(defn- with-editor
  "Calls `f` with a fake editor that Shift+Up, on the first line, acts on,
  each save of a block returning the next of the promises `saves`. `f` gets
  `:press!` (Shift+Up), `:edit!` (an edit of block id begins, its text the
  id), `:type!` (text typed at the end), `:esc!` (the editor is left),
  `:editing` (the block edited, or nil), `:did` (what the keys did so far:
  `[:save id]`, `[:select ids]`, `[:add id]`) and `:saved` (the editor's
  text at each save). Like the user's keys and clicks, each of `:press!`,
  `:edit!`, `:type!` and `:esc!` is a task of its own: it returns a promise
  of the next one."
  [saves f]
  (let [*edit (atom nil)
        *selected (atom [])
        *saves (atom saves)
        *did (atom [])
        *saved (atom [])
        input #js {:value ""}
        prev {"b4" "b3" "b3" "b2" "b2" "b1"}
        press! (editor/shortcut-select-up-down :up)]
    (p/with-redefs [state/editing? #(some? @*edit)
                    state/get-edit-block #(when-let [id @*edit] {:block/uuid id})
                    state/get-edit-session #(deref *session)
                    state/get-input (constantly input)
                    util/get-selection-start (constantly 0)
                    util/get-selection-end (constantly 0)
                    util/get-selection-direction (constantly "forward")
                    cursor/get-caret-pos (constantly nil)
                    cursor/textarea-cursor-rect-first-row? (constantly true)
                    state/get-editor-block-container #(some-> @*edit blocks)
                    editor/save-current-block! (fn [& _]
                                                 (swap! *did conj [:save @*edit])
                                                 (swap! *saved conj (.-value input))
                                                 (let [save (first @*saves)]
                                                   (swap! *saves rest)
                                                   save))
                    util/scroll-to-block (constantly nil)
                    state/exit-editing-and-set-selected-blocks! (fn [selected & _]
                                                                  (reset! *edit nil)
                                                                  (reset! *selected (vec selected))
                                                                  (swap! *did conj [:select (mapv #(.-id %) selected)]))
                    state/selection? #(seq @*selected)
                    state/get-selection-blocks #(deref *selected)
                    state/get-selection-direction (constantly :up)
                    editor/navigable-sibling-block (fn [block _f _opts]
                                                     (some-> (prev (.-id block)) blocks))
                    state/conj-selection-block! (fn [block _direction]
                                                  (swap! *selected conj block)
                                                  (swap! *did conj [:add (.-id block)]))
                    editor/show-action-bar! (constantly nil)]
      (f {:press! (fn []
                    (press! #js {:preventDefault identity :stopPropagation identity})
                    (p/delay 0))
          :edit! (fn [id]
                   (reset! *selected [])
                   (swap! *session inc)
                   (reset! *edit id)
                   (set! (.-value input) id)
                   (p/delay 0))
          :type! (fn [text]
                   (set! (.-value input) (str (.-value input) text))
                   (p/delay 0))
          :esc! (fn []
                  (reset! *edit nil)
                  (p/delay 0))
          :editing #(deref *edit)
          :did #(deref *did)
          :saved #(deref *saved)}))))

(deftest-async select-keys-pressed-during-the-save-act-once-the-block-is-selected
  (let [save (p/deferred)]
    (with-editor
      (repeat save)
      (fn [{:keys [press! edit! did]}]
        (p/do!
         (edit! "b3")
         (press!)
         (press!)
         (is (= [[:save "b3"]] (did))
             "the second press doesn't select the block again: it waits")
         (p/resolve! save true)
         (p/delay 0)
         (is (= [[:save "b3"] [:select ["b3"]] [:add "b2"]] (did))
             "once the save lands, the block is selected, then the second press adds the block above"))))))

(deftest-async select-key-waiting-on-a-failed-save-selects-from-the-editor-again
  (let [failed (p/deferred)
        save (p/deferred)]
    (with-editor
      [failed save]
      (fn [{:keys [press! edit! did]}]
        (p/do!
         (edit! "b3")
         (press!)
         (press!)
         (press!)
         (p/reject! failed (ex-info "save failed" {}))
         (p/delay 0)
         (is (= [[:save "b3"] [:save "b3"]] (did))
             "the save failed, still editing: the second press saves and selects the block, and the third waits for that")
         (p/resolve! save true)
         (p/delay 0)
         (is (= [[:save "b3"] [:save "b3"] [:select ["b3"]] [:add "b2"]] (did))
             "once that save lands, the block is selected, then the third press adds the block above"))))))

(deftest-async select-key-in-another-edit-saves-that-block-at-once
  (let [save-b3 (p/deferred)
        save-b4 (p/deferred)]
    (with-editor
      [save-b3 save-b4]
      (fn [{:keys [press! edit! editing did]}]
        (p/do!
         (edit! "b3")
         (press!)
         (press!)
         ;; another block edited while b3's save is on its way
         (edit! "b4")
         (press!)
         (is (= [[:save "b3"] [:save "b4"]] (did))
             "the key in b4's edit doesn't wait for b3's save: it saves b4 at once")
         (p/resolve! save-b3 true)
         (p/delay 0)
         (is (= [[:save "b3"] [:save "b4"]] (did))
             "b3's save landed: b4's editor isn't closed, b3 isn't selected, and the key queued in b3's edit does nothing")
         (is (= "b4" (editing)) "b4 is still edited")
         (p/resolve! save-b4 true)
         (p/delay 0)
         (is (= [[:save "b3"] [:save "b4"] [:select ["b4"]]] (did))
             "once b4's save lands, its key selects b4"))))))

(deftest-async select-key-queued-in-an-edit-left-does-nothing
  (p/do!
   (let [save (p/deferred)]
     (with-editor
       (repeat save)
       (fn [{:keys [press! edit! did editing]}]
         (p/do!
          (edit! "b3")
          (press!)
          (press!)
          ;; another block edited before the save lands
          (edit! "b4")
          (p/resolve! save true)
          (p/delay 0)
          (is (= [[:save "b3"]] (did))
              "b3's save landed after b4's edit began: nothing selected, and the key queued in b3's edit does nothing")
          (is (= "b4" (editing)) "b4 is still edited")))))
   (let [save (p/deferred)]
     (with-editor
       (repeat save)
       (fn [{:keys [press! edit! esc! did editing]}]
         (p/do!
          (edit! "b3")
          (press!)
          (press!)
          ;; the editor left (Esc) before the save lands
          (esc!)
          (p/resolve! save true)
          (p/delay 0)
          (is (= [[:save "b3"]] (did))
              "b3's save landed after the editor was left: nothing selected, and the key queued does nothing")
          (is (nil? (editing)) "no block edited")))))
   (let [failed (p/deferred)]
     (with-editor
       (repeat failed)
       (fn [{:keys [press! edit! did editing]}]
         (p/do!
          (edit! "b3")
          (press!)
          (press!)
          (edit! "b4")
          (p/reject! failed (ex-info "save failed" {}))
          (p/delay 0)
          (is (= [[:save "b3"]] (did))
              "b3's save failed after b4's edit began: the key queued in b3's edit doesn't save b4")
          (is (= "b4" (editing)) "b4 is still edited")))))))

(deftest-async text-typed-while-the-save-is-on-its-way-is-saved-before-the-block-is-selected
  (p/do!
   (let [save (p/deferred)
         save-typed (p/deferred)]
     (with-editor
       [save save-typed]
       (fn [{:keys [press! edit! type! did saved editing]}]
         (p/do!
          (edit! "b3")
          (type! " edited")
          (press!)
          (type! "fresh")
          (p/resolve! save true)
          (p/delay 0)
          (is (= [[:save "b3"] [:save "b3"]] (did))
              "the save landed, the editor with text typed since: that's saved, the editor not closed")
          (is (= ["b3 edited" "b3 editedfresh"] (saved)) "the text typed is in the second save")
          (is (= "b3" (editing)) "b3 is still edited")
          (p/resolve! save-typed true)
          (p/delay 0)
          (is (= [[:save "b3"] [:save "b3"] [:select ["b3"]]] (did))
              "once the text typed is saved, the block is selected")))))
   (let [save (p/deferred)
         save-typed (p/deferred)]
     (with-editor
       [save save-typed]
       (fn [{:keys [press! edit! type! did saved editing]}]
         (p/do!
          (edit! "b3")
          (type! " edited")
          (press!)
          (type! "fresh")
          (press!)
          (is (= [[:save "b3"]] (did)) "the second press waits")
          (p/resolve! save true)
          (p/delay 0)
          (is (= [[:save "b3"] [:save "b3"]] (did))
              "the save landed, the editor with text typed since: that's saved, the editor not closed")
          (is (= ["b3 edited" "b3 editedfresh"] (saved)) "the text typed between the presses is in the second save")
          (is (= "b3" (editing)) "b3 is still edited")
          (p/resolve! save-typed true)
          (p/delay 0)
          (is (= [[:save "b3"] [:save "b3"] [:select ["b3"]] [:add "b2"]] (did))
              "once the text typed is saved, the block is selected, then the second press adds the block above")))))
   (let [save (p/deferred)
         save-typed (p/deferred)
         save-typed-more (p/deferred)]
     (with-editor
       [save save-typed save-typed-more]
       (fn [{:keys [press! edit! type! did saved editing]}]
         (p/do!
          (edit! "b3")
          (type! " edited")
          (press!)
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
          (is (= [[:save "b3"] [:save "b3"] [:save "b3"] [:select ["b3"]]] (did))
              "once all the text typed is saved, the block is selected")))))))
