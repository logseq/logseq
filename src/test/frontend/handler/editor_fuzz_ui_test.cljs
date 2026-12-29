(ns frontend.handler.editor-fuzz-ui-test
  (:require [clojure.test :refer [async deftest is testing use-fixtures]]
            [frontend.db.async :as db-async]
            [frontend.db.subs :as db-subs]
            [frontend.handler.editor :as editor]
            [frontend.state :as state]
            [frontend.test.helper :as test-helper]
            [frontend.util :as util]
            [frontend.util.cursor :as cursor]
            [promesa.core :as p]))

(use-fixtures :each {:before (fn []
                              (async done
                                     (test-helper/start-test-db!)
                                     (done)))
                     :after (fn []
                              (state/set-current-repo! nil)
                              (test-helper/destroy-test-db!))})

(def ^:private numbering-block-id #uuid "11111111-1111-1111-1111-111111111111")

(defn- renderer-snapshot-numbered
  "The renderer's snapshot of the block after it was numbered while it was being edited."
  [block-uuid]
  {:status :ready
   :value {:block/uuid block-uuid
           :logseq.property/order-list-type {:block/title "number"}}})

(deftest backspace-at-start-of-a-block-numbered-while-editing-removes-the-number-test
  (let [stale-block {:db/id 1
                     :block/uuid numbering-block-id
                     :block/title ""
                     :block/page {:db/id 10}}
        removed (atom [])
        deleted (atom [])]
    (async done
      (-> (p/with-redefs [state/get-input (constantly #js {:value ""})
                          cursor/pos (constantly 0)
                          util/stop (constantly nil)
                          state/get-current-repo (constantly test-helper/test-db)
                          state/get-edit-block (constantly stale-block)
                          db-async/<get-block-sibling (fn [& _] (p/resolved nil))
                          db-subs/block-snapshot renderer-snapshot-numbered
                          editor/get-state (constantly {:config {}})
                          editor/save-current-block! (constantly nil)
                          editor/remove-block-own-order-list-type! (fn [block]
                                                                     (swap! removed conj (:block/uuid block)))
                          editor/delete-block-inner! (fn [& args]
                                                       (swap! deleted conj args))
                          util/get-prev-block-non-collapsed-non-embed (constantly nil)]
            (p/do!
             (#'editor/delete-block-when-zero-pos! nil)
             (is (= [numbering-block-id] @removed))
             (is (empty? @deleted))))
          (p/finally done)))))

(defn- backspace-in-empty-numbered-block
  "Backspace at position 0 of an empty block. `edit-block` is what the editor
  captured when editing started, `latest-block` what the renderer shows now."
  [edit-block latest-block]
  (let [calls (atom [])]
    (-> (p/with-redefs [state/get-input (constantly #js {:value ""})
                        cursor/pos (constantly 0)
                        util/stop (constantly nil)
                        state/get-current-repo (constantly test-helper/test-db)
                        state/get-edit-block (constantly edit-block)
                        editor/get-state (constantly {:config {}})
                        util/get-prev-block-non-collapsed-non-embed (constantly nil)
                        db-async/<get-block-sibling (fn [& _] (p/resolved nil))
                        db-subs/block-snapshot (constantly {:status :ready :value latest-block})
                        editor/save-current-block! (fn [& _] (swap! calls conj :save))
                        editor/remove-block-own-order-list-type!
                        (fn [_block] (swap! calls conj :remove-list-type))
                        editor/delete-block-inner! (fn [& _] (swap! calls conj :delete-block))]
          (#'editor/delete-block-when-zero-pos! nil))
        (p/then (fn [] @calls)))))

(deftest backspace-in-numbered-block-uses-the-latest-list-type-test
  (async done
    (let [numbered {:db/id 1
                    :block/uuid #uuid "11111111-1111-1111-1111-111111111111"
                    :block/title ""
                    :block/page {:db/id 10}
                    :logseq.property/order-list-type {:block/title "number"}}
          plain (dissoc numbered :logseq.property/order-list-type)]
      (-> (p/let [first-backspace (backspace-in-empty-numbered-block numbered numbered)
                  second-backspace (backspace-in-empty-numbered-block numbered plain)]
            (is (= [:save :remove-list-type] first-backspace)
                "The first Backspace turns the numbered block back into a bullet")
            (is (= [:delete-block] second-backspace)
                "Once the list type is gone, Backspace deletes the block even though the editor still holds the block it captured when editing started"))
          (p/finally done)))))

(deftest db-collapsable-ignores-hidden-properties-test
  (testing "a block whose properties are all hidden has nothing to expand"
    (is (not (editor/db-collapsable?
              {:block/title "hidden only"
               :block.temp/property-keys [:user.property/p1 :user.property/p2]
               :block.temp/display-properties
               {:full-properties []
                :hidden-properties [{:property-id :user.property/p1}
                                    {:property-id :user.property/p2}]}}))))

  (testing "a visible property row makes the block collapsable"
    (is (editor/db-collapsable?
         {:block/title "visible and hidden"
          :block.temp/property-keys [:user.property/p1 :user.property/p2]
          :block.temp/display-properties
          {:full-properties [{:property-id :user.property/p1}]
           :hidden-properties [{:property-id :user.property/p2}]}})))

  (testing "shown hidden properties stay reopenable after the block is collapsed"
    (let [block-uuid (random-uuid)
          block {:block/uuid block-uuid
                 :block/title "hidden only"
                 :block.temp/display-properties
                 {:full-properties []
                  :hidden-properties [{:property-id :user.property/p1}]}}]
      (try
        (swap! state/*show-hidden-properties-block-ids conj block-uuid)
        (is (editor/db-collapsable? block))
        (is (not (editor/db-collapsable? (assoc block :block/uuid (random-uuid))))
            "Another block with hidden rows that are not shown has no arrow")
        (swap! state/*show-hidden-properties-block-ids disj block-uuid)
        (is (not (editor/db-collapsable? block))
            "Hiding them again removes the arrow")
        (finally
          (swap! state/*show-hidden-properties-block-ids disj block-uuid)))))

  (testing "query blocks stay collapsable when every property row is hidden"
    (is (editor/db-collapsable?
         {:block/title "query"
          :logseq.property/query {:block/title "q"}
          :block.temp/display-properties {:full-properties [] :hidden-properties []}}))))
