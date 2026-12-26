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

(defn- press-keys!
  "Presses Shift+Up `n` times, on the first line of the editor while editing,
  with `save-current-block!` returning the promises `saves`, in turn. Runs
  `then` on what the presses did so far, a vector of `[:save]`, `[:select
  blocks]` and `[:add block]`, and on a fn that returns that again later."
  [n saves then]
  (let [b1 #js {:id "b1"}
        b2 #js {:id "b2"}
        b3 #js {:id "b3"}
        *editing? (atom true)
        *selected (atom [])
        *saves (atom saves)
        *did (atom [])
        did #(deref *did)
        press! (editor/shortcut-select-up-down :up)]
    (p/with-redefs [state/editing? #(deref *editing?)
                    state/get-input (constantly #js {})
                    util/get-selection-start (constantly 0)
                    util/get-selection-end (constantly 0)
                    util/get-selection-direction (constantly "forward")
                    cursor/get-caret-pos (constantly nil)
                    cursor/textarea-cursor-rect-first-row? (constantly true)
                    state/get-editor-block-container (constantly b3)
                    editor/save-current-block! (fn [& _]
                                                 (swap! *did conj [:save])
                                                 (let [save (first @*saves)]
                                                   (swap! *saves rest)
                                                   save))
                    util/scroll-to-block (constantly nil)
                    state/exit-editing-and-set-selected-blocks! (fn [blocks & _]
                                                                  (reset! *editing? false)
                                                                  (reset! *selected (vec blocks))
                                                                  (swap! *did conj [:select (mapv #(.-id %) blocks)]))
                    state/selection? #(seq @*selected)
                    state/get-selection-blocks #(deref *selected)
                    state/get-selection-direction (constantly :up)
                    editor/navigable-sibling-block (fn [block _f _opts]
                                                     (condp identical? block b3 b2 b2 b1 nil))
                    state/conj-selection-block! (fn [block _direction]
                                                  (swap! *selected conj block)
                                                  (swap! *did conj [:add (.-id block)]))
                    editor/show-action-bar! (constantly nil)]
      (dotimes [_ n]
        (press! #js {:preventDefault identity :stopPropagation identity}))
      (then (did) did))))

(deftest-async select-keys-pressed-during-the-save-act-once-the-block-is-selected
  (let [save (p/deferred)]
    (press-keys! 2 (repeat save)
                 (fn [now did]
                   (is (= [[:save]] now)
                       "the second press doesn't select the block again: it waits")
                   (p/resolve! save true)
                   (p/do!
                    (p/delay 0)
                    (is (= [[:save] [:select ["b3"]] [:add "b2"]] (did))
                        "once the save lands, the block is selected, then the second press adds the block above"))))))

(deftest-async select-key-waiting-on-a-failed-save-selects-from-the-editor-again
  (let [failed (p/deferred)
        save (p/deferred)]
    (press-keys! 3 [failed save]
                 (fn [_ did]
                   (p/reject! failed (ex-info "save failed" {}))
                   (p/do!
                    (p/delay 0)
                    (is (= [[:save] [:save]] (did))
                        "the save failed, still editing: the second press saves and selects the block, and the third waits for that")
                    (p/resolve! save true)
                    (p/delay 0)
                    (is (= [[:save] [:save] [:select ["b3"]] [:add "b2"]] (did))
                        "once that save lands, the block is selected, then the third press adds the block above"))))))
