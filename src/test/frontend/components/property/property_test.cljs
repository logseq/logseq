(ns frontend.components.property.property-test
  (:require [cljs.test :refer [deftest is testing]]
            [frontend.components.property :as property-component]
            [frontend.db :as db]
            [frontend.state :as state]
            [logseq.db.frontend.entity-util :as entity-util]
            [logseq.db.frontend.property :as db-property]
            [logseq.outliner.property :as outliner-property]
            [logseq.shui.popup.core :as shui-popup]))

(deftest sanitize-property-values-for-display-filters-recycled-entity-values-test
  (let [active-value {:db/id 101
                      :block/title "Active"}
        recycled-value {:db/id 102
                        :block/title "Recycled"
                        :logseq.property/deleted-at 1}
        {:keys [properties recycled-only-property-ids]}
        (#'property-component/sanitize-property-values-for-display
         {:user.property/node #{active-value recycled-value}
          :user.property/single recycled-value
          :user.property/scalar "ok"})]
    (is (= #{active-value}
           (:user.property/node properties)))
    (is (nil? (:user.property/single properties)))
    (is (= "ok" (:user.property/scalar properties)))
    (is (= #{:user.property/single}
           recycled-only-property-ids))))

(deftest sanitize-property-values-for-display-marks-all-recycled-coll-as-hidden-test
  (let [recycled-a {:db/id 201
                    :block/title "Recycled A"
                    :logseq.property/deleted-at 1}
        recycled-b {:db/id 202
                    :block/title "Recycled B"
                    :logseq.property/deleted-at 2}
        {:keys [properties recycled-only-property-ids]}
        (#'property-component/sanitize-property-values-for-display
         {:user.property/nodes [recycled-a recycled-b]})]
    (is (nil? (:user.property/nodes properties)))
    (is (= #{:user.property/nodes}
           recycled-only-property-ids))))

(deftest toggle-hidden-properties-visibility-test
  (let [block-uuid (random-uuid)]
    (is (false? (property-component/hidden-properties-visible? block-uuid)))
    (property-component/toggle-hidden-properties-visibility! block-uuid)
    (is (true? (property-component/hidden-properties-visible? block-uuid)))
    (property-component/toggle-hidden-properties-visibility! block-uuid)
    (is (false? (property-component/hidden-properties-visible? block-uuid)))))

(deftest display-properties-keeps-other-position-properties-for-page-properties-test
  (let [property-id :user.property/date
        property {:db/id 2
                  :db/ident property-id
                  :logseq.property/type :date}
        block {:db/id 1
               :block/uuid (random-uuid)
               :block/properties {property-id "Jun 23rd, 2026"}
               :page? true}]
    (with-redefs [db/get-db (constantly ::db)
                  db/entity (fn [id]
                              (when (= id property-id)
                                property))
                  db-property/get-class-ordered-properties (constantly [])
                  entity-util/page? :page?
                  outliner-property/get-block-classes-properties (constantly {:all-classes []
                                                                              :classes-properties []})
                  outliner-property/property-with-other-position? (constantly true)
                  state/get-config (constantly {})]
      (is (= [[property-id "Jun 23rd, 2026"]]
             (vec (:full-properties
                   (#'property-component/display-properties block {:page-title? true} false)))))
      (is (empty?
           (:full-properties
            (#'property-component/display-properties block {:in-block-container? true} false)))))))

(deftest hand-over-add-property-morph-room-test
  (let [hand-over! #'property-component/hand-over-add-property-morph-room!
        popup-id :add-property-morph-hand-over
        *session (atom {:open? true})
        *picker? (atom false)
        content #js {:querySelector (fn [selector]
                                      (when (and @*picker?
                                                 (= selector ".ls-property-date-picker"))
                                        #js {}))}
        document #js {:querySelector (fn [_selector] content)}
        saved (.-document js/globalThis)
        make-room? #(:make-room? (second (shui-popup/get-popup popup-id)))]
    (shui-popup/show! [164 188 136 28] (fn [] [:div "Add property"])
                      {:id popup-id :make-room? false :auto-side? false})
    (set! (.-document js/globalThis) document)
    (try
      (testing "the combobox makes its own room: shui stays out"
        (hand-over! *session popup-id)
        (is (false? (make-room?)))
        (is (nil? (:room-handed-over? @*session))))
      (testing "a date picker taking over the popover hands making room to shui"
        (reset! *picker? true)
        (hand-over! *session popup-id)
        (is (true? (make-room?)))
        (is (true? (:room-handed-over? @*session))))
      (testing "once: it stays shui's until the combobox closes"
        (shui-popup/update-popup! popup-id :make-room? false)
        (hand-over! *session popup-id)
        (is (false? (make-room?))))
      (finally
        (set! (.-document js/globalThis) saved)
        (shui-popup/hide! popup-id)))))

(deftest new-property-next-step-test
  (testing "a node property goes on to choosing its tag, on a tag or a block"
    (is (= :choose-tag (property-component/new-property-next-step :node {:class-property? true})))
    (is (= :choose-tag (property-component/new-property-next-step :node {})))
    (is (= :choose-tag (property-component/new-property-next-step :node {:batch? true}))))
  (testing "a tag's property of any other type is done once its type is chosen"
    (doseq [type [:default :number :date :datetime :checkbox :url :asset]]
      (is (= :done (property-component/new-property-next-step type {:class-property? true}))
          (str type))))
  (testing "a property for several selected blocks picks no value here"
    (is (= :none (property-component/new-property-next-step :default {:batch? true})))
    (is (= :none (property-component/new-property-next-step :checkbox {:batch? true}))))
  (testing "a block's property gets its value the way its type takes one"
    (is (= :add-checkbox (property-component/new-property-next-step :checkbox {})))
    (is (= :edit-block (property-component/new-property-next-step :default {})))
    (is (= :edit-block (property-component/new-property-next-step :url {})))
    (is (= :pick-value (property-component/new-property-next-step :default {:closed-values? true})))
    (doseq [type [:number :date :datetime :asset]]
      (is (= :pick-value (property-component/new-property-next-step type {})) (str type)))))
