(ns frontend.components.property.config-test
  (:require ["react" :as react]
            ["react-dom/server" :as react-dom-server]
            [cljs.test :refer [deftest is testing]]
            [frontend.components.icon :as icon-component]
            [frontend.components.property.config :as property-config]
            [logseq.db.frontend.property.type :as db-property-type]
            [logseq.shui.ui :as shui]))

(defn- render-scope-checkbox-props
  "Renders `choice-base-edit-form` and returns the props of its
  `#scope-choice-to-tag` checkbox, or nil when the form has none."
  [block owner-block]
  (let [checkbox-props* (atom nil)
        stub (fn [& _] (.createElement react "div"))]
    (with-redefs [icon-component/icon-picker stub
                  shui/input stub
                  shui/textarea stub
                  shui/button stub
                  shui/checkbox (fn [props]
                                  (reset! checkbox-props* props)
                                  (.createElement react "div"))]
      (.renderToStaticMarkup react-dom-server
                             (property-config/choice-base-edit-form nil block owner-block)))
    @checkbox-props*))

(deftest choice-base-edit-form-scope-checkbox-test
  (let [owner-class {:db/id 123 :block/title "Device" :block/tags [{:db/ident :logseq.class/Tag}]}
        owner-page {:db/id 456 :block/title "device-type" :block/tags []}]
    (testing "Adding a choice from a tag starts with Scope choice to #tag ticked"
      (let [props (render-scope-checkbox-props {:create? true} owner-class)]
        (is (= "scope-choice-to-tag" (:id props)))
        (is (true? (:checked props)))))

    (testing "No scope checkbox outside a tag or when editing an existing choice"
      (is (nil? (render-scope-checkbox-props {:create? true} owner-page)))
      (is (nil? (render-scope-checkbox-props {:block/uuid (random-uuid) :block/title "wired"}
                                             owner-class))))))

(deftest closed-choice-scope-opts-test
  (let [owner-class {:db/id 123 :block/tags [{:db/ident :logseq.class/Tag}]}
        owner-page {:db/id 456 :block/tags []}]
    (testing "Closed choice scope opts stay global when the toggle is off"
      (is (= {}
             (property-config/->closed-choice-scope-opts {:owner-block owner-class
                                                          :scoped-to-owner? false}))
          "No scoped-class-id when toggle is off"))

    (testing "Create can opt into class-scoped choice"
      (is (= {:scoped-class-id 123}
             (property-config/->closed-choice-scope-opts {:owner-block owner-class
                                                          :scoped-to-owner? true}))
          "scoped-class-id is included only when toggle is on"))

    (testing "Non-class owner never sets scoped-class-id"
      (is (= {}
             (property-config/->closed-choice-scope-opts {:owner-block owner-page
                                                          :scoped-to-owner? true}))))))

(deftest remove-choice-scope-for-owner-tag-tx-data-test
  (testing "Retract scope only for current owner tag"
    (let [choice {:db/id 11
                  :logseq.property/choice-classes [{:db/id 21} {:db/id 22}]}
          owner-block {:db/id 22}]
      (is (= [[:db/retract 11 :logseq.property/choice-classes 22]]
             (property-config/->remove-choice-scope-for-owner-tag-tx-data
              {:choice choice :owner-block owner-block})))))

  (testing "No tx-data when current owner tag is not in scoped classes"
    (let [choice {:db/id 11
                  :logseq.property/choice-classes [{:db/id 21}]}
          owner-block {:db/id 22}]
      (is (= []
             (property-config/->remove-choice-scope-for-owner-tag-tx-data
              {:choice choice :owner-block owner-block}))))))

(deftest use-choice-in-owner-tag-tx-data-test
  (testing "Add owner tag to scoped choice from another tag"
    (let [choice {:db/id 11
                  :logseq.property/choice-classes [{:db/id 21}]}
          owner-block {:db/id 22}]
      (is (= [[:db/add 11 :logseq.property/choice-classes 22]]
             (property-config/->use-choice-in-owner-tag-tx-data
              {:choice choice :owner-block owner-block})))))

  (testing "No tx-data for global choice"
    (is (= []
           (property-config/->use-choice-in-owner-tag-tx-data
            {:choice {:db/id 11}
             :owner-block {:db/id 22}}))))

  (testing "No tx-data when owner is already in scoped classes"
    (let [choice {:db/id 11
                  :logseq.property/choice-classes [{:db/id 21} {:db/id 22}]}
          owner-block {:db/id 22}]
      (is (= []
             (property-config/->use-choice-in-owner-tag-tx-data
              {:choice choice :owner-block owner-block}))))))

(deftest choice-scoped-from-other-tags?-test
  (testing "True when choice is scoped and current owner tag is not included"
    (is (true?
         (property-config/choice-scoped-from-other-tags?
          {:choice {:logseq.property/choice-classes [{:db/id 21}]}
           :owner-block {:db/id 22 :block/tags [{:db/ident :logseq.class/Tag}]}}))))

  (testing "False for global choice"
    (is (false?
         (property-config/choice-scoped-from-other-tags?
          {:choice {}
           :owner-block {:db/id 22 :block/tags [{:db/ident :logseq.class/Tag}]}}))))

  (testing "False when current owner tag is in scope"
    (is (false?
         (property-config/choice-scoped-from-other-tags?
          {:choice {:logseq.property/choice-classes [{:db/id 21} {:db/id 22}]}
           :owner-block {:db/id 22 :block/tags [{:db/ident :logseq.class/Tag}]}})))))

(deftest choice-deletable?-test
  (testing "Non-class choices are deletable"
    (is (true?
         (property-config/choice-deletable?
          {:owner-class? false
           :global-choice? true
           :scoped-choice-from-other-tags? false
           :choice {:db/id 11 :block/title "Quick Tip"}}))))

  (testing "Global non-empty choices stay protected in a tag panel"
    (is (false?
         (property-config/choice-deletable?
          {:owner-class? true
           :global-choice? true
           :scoped-choice-from-other-tags? false
           :choice {:db/id 11 :block/title "Quick Tip"}}))))

  (testing "Global empty choices can be deleted from a tag panel"
    (is (true?
         (property-config/choice-deletable?
          {:owner-class? true
           :global-choice? true
           :scoped-choice-from-other-tags? false
           :choice {:db/id 11 :block/title ""}}))))

  (testing "Choices scoped to other tags are not deletable"
    (is (false?
         (property-config/choice-deletable?
          {:owner-class? true
           :global-choice? false
           :scoped-choice-from-other-tags? true
           :choice {:db/id 11 :block/title ""}})))))

(deftest property-type-options-test
  (testing "every type a user can pick has an icon and a line on what it holds"
    (doseq [type db-property-type/user-built-in-property-types]
      (let [[icon extension?] (property-config/property-type-option-icon type)]
        (is (and (string? icon) (seq icon)) (str type))
        (is (boolean? extension?) (str type)))
      (is (string? (property-config/property-type-description type)) (str type))))
  (testing "an internal type gets a fallback icon and no description"
    (is (string? (first (property-config/property-type-option-icon :string))))
    (is (nil? (property-config/property-type-description :string)))))
