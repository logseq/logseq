(ns logseq.e2e.plugins-basic-test
  (:require
   [clojure.set :as set]
   [clojure.string :as string]
   [clojure.test :refer [deftest testing is use-fixtures]]
   [logseq.e2e.api :refer [ls-api-call!]]
   [logseq.e2e.assert :as assert]
   [logseq.e2e.block :as b]
   [logseq.e2e.fixtures :as fixtures]
   [logseq.e2e.keyboard :as k]
   [logseq.e2e.page :as page]
   [logseq.e2e.util :as util]
   [wally.main :as w]
   [wally.repl :as repl]))

(use-fixtures :once fixtures/open-page)
(use-fixtures :each fixtures/new-logseq-page)

(defn ->user-ident
  [property-name]
  (str ":user.property/" property-name))

(defonce ^:private *property-idx (atom 0))
(defn- new-property
  []
  (str "test-property-" (swap! *property-idx inc)))

(defn- assert-api-ls-block!
  ([ret] (assert-api-ls-block! ret 1))
  ([ret-or-uuid count]
   (let [uuid' (or (get ret-or-uuid "uuid") ret-or-uuid)]
     (is (string? uuid'))
     (assert/assert-have-count (str "#ls-block-" uuid') count)
     uuid')))

(deftest editor-apis-test
  (testing "editor related apis"
    (page/new-page "test-block-apis")
    (ls-api-call! :ui.showMsg "hello world" "info")
    (let [ret (ls-api-call! :editor.appendBlockInPage "test-block-apis" "append-block-in-page-0")
          ret1 (ls-api-call! :editor.appendBlockInPage "append-block-in-current-page-0")
          uuid' (assert-api-ls-block! ret)]
      (assert-api-ls-block! ret1)
      (-> (ls-api-call! :editor.insertBlock uuid' "insert-0")
          (assert-api-ls-block!))
      (ls-api-call! :editor.updateBlock uuid' "append-but-updated-0")
      (k/esc)
      (w/wait-for ".block-title-wrap:text('append-but-updated-0')")
      (ls-api-call! :editor.removeBlock uuid')
      (assert-api-ls-block! uuid' 0))))

(deftest append-block-in-page-stays-at-page-root-test
  (page/new-page "test-append-block-root")
  (let [page (ls-api-call! :editor.getPage "test-append-block-root")
        root (ls-api-call! :editor.appendBlockInPage "test-append-block-root" "root")
        nested (ls-api-call! :editor.insertBlock (get root "uuid") "nested-1" {:sibling false})
        _ (ls-api-call! :editor.insertBlock (get nested "uuid") "nested-2" {:sibling true})
        appended (ls-api-call! :editor.appendBlockInPage "test-append-block-root" "appended")
        appended-block (ls-api-call! :editor.getBlock (get appended "uuid"))]
    (is (= (get page "id")
           (get-in appended-block ["parent" "id"])))))

(deftest block-properties-test
  (testing "block properties related apis"
    (page/new-page "test-block-properties-apis")
    (let [ret (ls-api-call! :editor.appendBlockInPage "test-block-properties-apis" "block-in-page-0" {:properties {:new-p1 1}})
          uuid' (assert-api-ls-block! ret)
          prop1 (ls-api-call! :editor.getBlockProperty uuid' "new-p1")
          props1 (ls-api-call! :editor.getBlockProperties uuid' "new-p1")
          props2 (ls-api-call! :editor.getPageProperties "test-block-properties-apis")]
      (w/wait-for ".property-k:text('new-p1')")
      (is (= 1 (get prop1 "value")))
      (is (= (get prop1 "ident") ":user.property/new-p1"))
      (is (= 1 (get props1 ":user.property/new-p1")))
      (is (= ["Page"] (get props2 ":block/tags")))
      (ls-api-call! :editor.upsertBlockProperty uuid' "p2" "p2")
      (ls-api-call! :editor.upsertBlockProperty uuid' "p3" true)
      (ls-api-call! :editor.upsertBlockProperty uuid' "p4" {:a 1, :b [2, 3]})
      (let [prop2 (ls-api-call! :editor.getBlockProperty uuid' "p2")
            prop3 (ls-api-call! :editor.getBlockProperty uuid' "p3")
            prop4 (ls-api-call! :editor.getBlockProperty uuid' "p4")]
        (w/wait-for ".property-k:text('p2')")
        (is (= "p2" (get prop2 "value")))
        (is (true? prop3))
        (is (= prop4 {"a" 1, "b" [2 3]})))
      (ls-api-call! :editor.removeBlockProperty uuid' "p4")
      ;; wait for react re-render
      (util/wait-timeout 16)
      (is (nil? (w/find-one-by-text ".property-k" "p4")))
      (ls-api-call! :editor.upsertBlockProperty uuid' "p3" false)
      (ls-api-call! :editor.upsertBlockProperty uuid' "p2" "p2-updated")
      (w/wait-for ".block-title-wrap:text('p2-updated')")
      (let [props (ls-api-call! :editor.getBlockProperties uuid')]
        (is (= (get props ":user.property/p3") false))
        (is (= (get props ":user.property/p2") "p2-updated"))))))

(deftest property-upsert-test
  (testing "property with default settings"
    (let [p (new-property)]
      (ls-api-call! :editor.upsertProperty p)
      (let [property (ls-api-call! :editor.getProperty p)]
        (is (= "default" (get property "type")))
        (is (= ":db.cardinality/one" (get property "cardinality"))))))
  (testing "property with specified cardinality && type"
    (let [p (new-property)]
      (ls-api-call! :editor.upsertProperty p {:type "number"
                                              :cardinality "one"})
      (let [property (ls-api-call! :editor.getProperty p)]
        (is (= "number" (get property "type")))
        (is (= ":db.cardinality/one" (get property "cardinality")))))
    (let [p (new-property)]
      (ls-api-call! :editor.upsertProperty p {:type "number"
                                              :cardinality "many"})
      (let [property (ls-api-call! :editor.getProperty p)]
        (is (= "number" (get property "type")))
        (is (= ":db.cardinality/many" (get property "cardinality"))))
      (ls-api-call! :editor.upsertProperty p {:type "default"})
      (let [property (ls-api-call! :editor.getProperty p)]
        (is (= "default" (get property "type"))))))
  ;; TODO: How to test against eval-js errors on playwright?
  #_(testing ":checkbox property doesn't allow :many cardinality"
      (let [p (new-property)]
        (ls-api-call! :editor.upsertProperty p {:type "checkbox"
                                                :cardinality "many"}))))

(deftest property-related-test
  (testing "properties management related apis"
    (doseq [property-type ["default" "number" "date" "datetime" "checkbox" "url" "node" "json" "string"]]
      (let [property-name (new-property)
            _ (ls-api-call! :editor.upsertProperty property-name {:type property-type})
            property (ls-api-call! :editor.getProperty property-name)]
        (is (= (get property "ident") (str ":user.property/" property-name)))
        (is (= (get property "type") property-type))
        (ls-api-call! :editor.removeProperty property-name)
        (is (nil? (ls-api-call! :editor.getProperty property-name)))))))

(deftest insert-block-with-properties
  (testing "insert block with properties"
    (let [page "insert-block-properties-test"
          _ (page/new-page page)
          ;; :checkbox, :number, :url, :json can be inferred and default to :default, but not for :page
          b1 (ls-api-call! :editor.insertBlock page "b1" {:properties {"x1" true
                                                                       "x2" "https://logseq.com"
                                                                       "x3" 1
                                                                       "x4" [1]
                                                                       "x5" {:foo "bar"}
                                                                       "x6" "Page x"
                                                                       "x7" ["Page y" "Page z"]
                                                                       "x8" "some content"}
                                                          :schema {"x6" {:type "page"}
                                                                   "x7" {:type "page"}}})]
      (is (true? (get b1 (->user-ident "x1"))))
      (is (= "https://logseq.com" (-> (ls-api-call! :editor.getBlock (get b1 (->user-ident "x2")))
                                      (get "title"))))
      (is (= 1 (-> (ls-api-call! :editor.getBlock (get b1 (->user-ident "x3")))
                   (get ":logseq.property/value"))))
      (is (= 1 (-> (ls-api-call! :editor.getBlock (first (get b1 (->user-ident "x4"))))
                   (get ":logseq.property/value"))))
      (is (= "{\"foo\":\"bar\"}" (get b1 (->user-ident "x5"))))
      (let [page-x (ls-api-call! :editor.getBlock (get b1 (->user-ident "x6")))]
        (is (= "page x" (get page-x "name"))))
      (is (= ["page y" "page z"] (map #(-> (ls-api-call! :editor.getBlock %)
                                           (get "name")) (get b1 (->user-ident "x7")))))
      (let [x8-block-value (ls-api-call! :editor.getBlock (get b1 (->user-ident "x8")))]
        (is (= "some content" (get x8-block-value "title")))
        (is (some? (get x8-block-value "page")))))))

(deftest update-block-with-properties
  (testing "update block with properties"
    (let [page "update-block-properties-test"
          _ (page/new-page page)
          block (ls-api-call! :editor.insertBlock page "b1")
          _ (ls-api-call! :editor.updateBlock (get block "uuid")
                          "b1-new-content"
                          {:properties {"y1" true
                                        "y2" "https://logseq.com"
                                        "y3" 1
                                        "y4" [1]
                                        "y5" {:foo "bar"}
                                        "y6" "Page x"
                                        "y7" ["Page y" "Page z"]
                                        "y8" "some content"}
                           :schema {"y6" {:type "page"}
                                    "y7" {:type "page"}}})
          b1 (ls-api-call! :editor.getBlock (get block "uuid"))]
      (is (true? (get b1 (->user-ident "y1"))))
      (is (= "https://logseq.com" (-> (ls-api-call! :editor.getBlock (get-in b1 [(->user-ident "y2") "id"]))
                                      (get "title"))))
      (is (= 1 (-> (ls-api-call! :editor.getBlock (get-in b1 [(->user-ident "y3") "id"]))
                   (get ":logseq.property/value"))))
      (is (= 1 (-> (ls-api-call! :editor.getBlock (get (first (get b1 (->user-ident "y4"))) "id"))
                   (get ":logseq.property/value"))))
      (is (= "{\"foo\":\"bar\"}" (get b1 (->user-ident "y5"))))
      (let [page-x (ls-api-call! :editor.getBlock (get-in b1 [(->user-ident "y6") "id"]))]
        (is (= "page x" (get page-x "name"))))
      (is (= ["page y" "page z"] (map #(-> (ls-api-call! :editor.getBlock %)
                                           (get "name"))
                                      (map #(get % "id") (get b1 (->user-ident "y7"))))))
      (let [y8-block-value (ls-api-call! :editor.getBlock (get-in b1 [(->user-ident "y8") "id"]))]
        (is (= "some content" (get y8-block-value "title")))
        (is (some? (get y8-block-value "page")))))))

(deftest insert-batch-blocks-test
  (testing "insert batch blocks"
    (let [page "insert batch blocks"
          _ (page/new-page page)
          page-uuid (get (ls-api-call! :editor.getBlock page) "uuid")
          result (ls-api-call! :editor.insertBatchBlock page-uuid
                               [{:content "b1"
                                 :children [{:content "b1.1"
                                             :children [{:content "b1.1.1"}
                                                        {:content "b1.1.2"}]}
                                            {:content "b1.2"}]}
                                {:content "b2"}])
          contents (util/get-page-blocks-contents)]
      (is (= contents ["b1" "b1.1" "b1.1.1" "b1.1.2" "b1.2" "b2"]))
      (is (= (map #(get % "title") result) ["b1" "b1.1" "b1.1.1" "b1.1.2" "b1.2" "b2"]))))
  (testing "insert batch blocks with properties"
    (let [page "insert batch blocks with properties"
          _ (page/new-page page)
          page-uuid (get (ls-api-call! :editor.getBlock page) "uuid")
          result (ls-api-call! :editor.insertBatchBlock page-uuid
                               [{:content "b1"
                                 :children [{:content "b1.1"
                                             :children [{:content "b1.1.1"
                                                         :properties {"z3" "Page 1"
                                                                      "z4" ["Page 2" "Page 3"]}}
                                                        {:content "b1.1.2"}]}
                                            {:content "b1.2"}]
                                 :properties {"z1" "test"
                                              "z2" true}}
                                {:content "b2"}]
                               {:schema {"z3" "page"
                                         "z4" "page"}})
          _ (assert/assert-is-visible ".block-title-wrap:text('Page 3')")
          contents (util/get-page-blocks-contents)]
      (is (= contents
             ["b1" "test" "b1.1" "b1.1.1" "Page 1" "Page 2" "Page 3" "b1.1.2" "b1.2" "b2"]))
      (is (true? (get (first result) (->user-ident "z2")))))))

(deftest create-page-test
  (testing "create page"
    (let [result (ls-api-call! :editor.createPage "Test page 1")]
      (is (= "Test page 1" (get result "title")))
      (is
       (=
        ":logseq.class/Page"
        (-> (ls-api-call! :editor.getBlock (first (get result "tags")))
            (get "ident"))))))

  (testing "create page with properties"
    (let [result (ls-api-call! :editor.createPage "Test page 2"
                               {:px1 "test"
                                :px2 1
                                :px3 "Page 1"
                                :px4 ["Page 2" "Page 3"]}
                               {:schema {:px3 {:type "page"}
                                         :px4 {:type "page"}}})
          page (ls-api-call! :editor.getBlock "Test page 2")]
      (is (= "Test page 2" (get result "title")))
      (is
       (=
        ":logseq.class/Page"
        (-> (ls-api-call! :editor.getBlock (first (get result "tags")))
            (get "ident"))))
      ;; verify properties
      (is (= "test" (-> (ls-api-call! :editor.getBlock (get-in page [(->user-ident "px1") "id"]))
                        (get "title"))))
      (is (= 1 (-> (ls-api-call! :editor.getBlock (get-in page [(->user-ident "px2") "id"]))
                   (get ":logseq.property/value"))))
      (let [page-1 (ls-api-call! :editor.getBlock (get-in page [(->user-ident "px3") "id"]))]
        (is (= "page 1" (get page-1 "name"))))
      (is (= ["page 2" "page 3"] (map #(-> (ls-api-call! :editor.getBlock %)
                                           (get "name"))
                                      (map #(get % "id") (get page (->user-ident "px4"))))))))

  (testing "create tag page"
    (let [result (ls-api-call! :editor.createPage "Tag new"
                               {}
                               {:class true})]
      (is
       (=
        ":logseq.class/Tag"
        (-> (ls-api-call! :editor.getBlock (first (get result "tags")))
            (get "ident")))))))

(deftest get-all-tags-test
  (testing "get_all_tags"
    (let [result (ls-api-call! :editor.get_all_tags)
          built-in-tags #{":logseq.class/Template"
                          ":logseq.class/Query"
                          ":logseq.class/Math-block"
                          ":logseq.class/Task"
                          ":logseq.class/Code-block"
                          ":logseq.class/Card"
                          ":logseq.class/Quote-block"
                          ":logseq.class/Cards"}]
      (is (set/subset? built-in-tags (set (map #(get % "ident") result)))))))

(deftest get-all-properties-test
  (testing "get_all_properties"
    (let [result (ls-api-call! :editor.get_all_properties)]
      (is (>= (count result) 20)))))

(deftest get-tag-objects-test
  (testing "get_tag_objects"
    (let [page "tag objects test"
          _ (page/new-page page)
          _ (ls-api-call! :editor.insertBlock page "task 1"
                          {:properties {"logseq.property/status" "Doing"}})
          result (ls-api-call! :editor.get_tag_objects "logseq.class/Task")]
      (is (= (count result) 1))
      (is (= "task 1" (get (first result) "title"))))))

(deftest create-and-get-tag-test
  (testing "create and get tag with title or ident"
    (let [title "book1"
          tag1 (ls-api-call! :editor.createTag title)
          ident (get tag1 "ident")
          tag2 (ls-api-call! :editor.getTag title)
          tag3 (ls-api-call! :editor.getTag ident)
          tag4 (ls-api-call! :editor.getTag (get tag1 "uuid"))]
      (is (string/starts-with? ident ":user.class/") "create tag with title from HTTP API as user")
      (is (= (get tag2 "ident") ident) "get tag with title")
      (is (= (get tag3 "title") title) "get tag with ident")
      (is (= (get tag4 "title") title) "get tag with uuid")))

  (testing "create tag with tagProperties"
    (let [tag-props [{:name "prop1"}
                     {:name "prop2" :schema {:type "number"}}
                     {:name "prop3" :schema {:type "checkbox"}}]
          tag (ls-api-call! :editor.createTag "tag-with-props" {:tagProperties tag-props})
          props (get tag ":logseq.property.class/properties")]
      (is (= 3 (count props)) "tag has 3 properties")))

  (testing "add and remove tag extends"
    (let [tag1 (ls-api-call! :editor.createTag "tag1")
          tag2 (ls-api-call! :editor.createTag "tag2")
          tag3 (ls-api-call! :editor.createTag "tag3")
          id1 (get tag1 "id")
          id2 (get tag2 "id")
          id3 (get tag3 "id")
          _ (ls-api-call! :editor.addTagExtends id1 id2)
          tag1 (ls-api-call! :editor.getTag id1)]
      (is (= (get tag1 ":logseq.property.class/extends") [id2]) "tag1 extends tag2 with db id")
      (let [_ (ls-api-call! :editor.addTagExtends id1 id3)
            tag1 (ls-api-call! :editor.getTag id1)]
        (is (= (get tag1 ":logseq.property.class/extends") [id2 id3]) "tag1 extends tag2,tag3 with db ids")))))

(deftest http-api-reuses-ui-tag-test
  (testing "createTag reuses an existing user-namespace tag created in the UI"
    (page/new-page "http-api-reuse-tag")
    (b/new-block "tagged")
    (util/set-tag "UiSharedTag")
    (util/exit-edit)
    (let [before (ls-api-call! :editor.getTagsByName "UiSharedTag")
          created (ls-api-call! :editor.createTag "UiSharedTag")
          after (ls-api-call! :editor.getTagsByName "UiSharedTag")]
      (is (= 1 (count before)) "UI created one user tag")
      (is (string/starts-with? (str (get (first before) "ident")) ":user.class/"))
      (is (= (get (first before) "uuid") (get created "uuid"))
          "HTTP API createTag returns the existing user tag")
      (is (= 1 (count after)) "createTag must not duplicate the UI tag"))))

(deftest get-tags-by-name-test
  (testing "get tags by exact name"
    (let [tag-name "product"
          tag1 (ls-api-call! :editor.createTag tag-name)
          result (ls-api-call! :editor.getTagsByName tag-name)]
      (is (= 1 (count result)) "should return exactly one tag")
      (is (= (get tag1 "uuid") (get (first result) "uuid")) "should return the created tag")
      (is (= (get tag1 "title") (get (first result) "title")) "tag title should match")))

  (testing "get tags by name is case-insensitive"
    (let [tag-name "TestTag123"
          _ (ls-api-call! :editor.createTag tag-name)
          result-lower (ls-api-call! :editor.getTagsByName "testtag123")
          result-upper (ls-api-call! :editor.getTagsByName "TESTTAG123")
          result-mixed (ls-api-call! :editor.getTagsByName "TeStTaG123")]
      (is (= 1 (count result-lower)) "should find tag with lowercase search")
      (is (= 1 (count result-upper)) "should find tag with uppercase search")
      (is (= 1 (count result-mixed)) "should find tag with mixed case search")
      (is (= (get (first result-lower) "uuid") (get (first result-upper) "uuid")) "all searches should return same tag")
      (is (= (get (first result-lower) "uuid") (get (first result-mixed) "uuid")) "all searches should return same tag")))

  (testing "get tags by name returns empty array for non-existent tag"
    (let [result (ls-api-call! :editor.getTagsByName "NonExistentTag12345")]
      (is (empty? result) "should return empty array for non-existent tag")))

  (testing "get tags by name filters out non-tag pages"
    (let [page-name "regular-page"
          _ (page/new-page page-name)
          result (ls-api-call! :editor.getTagsByName page-name)]
      (is (empty? result) "should not return regular pages, only tags")))

  (testing "get tags by name with multiple tags having similar names"
    (let [_tag1 (ls-api-call! :editor.createTag "category")
          _tag2 (ls-api-call! :editor.createTag "Category")
          result (ls-api-call! :editor.getTagsByName "category")]
      ;; Due to case-insensitive name normalization, both tags should be the same
      (is (>= (count result) 1) "should return at least one tag")
      ;; Verify the result contains valid tag structure
      (is (string? (get (first result) "uuid")) "returned tag should have uuid")
      (is (string? (get (first result) "title")) "returned tag should have title"))))

(deftest set-property-node-tags
  (testing "set property node tags"
    (let [property-name (new-property)
          _ (ls-api-call! :editor.upsertProperty property-name {:type "node"})
          tag1 (ls-api-call! :editor.createTag "Tag A")
          tag2 (ls-api-call! :editor.createTag "Tag B")
          tags [(get tag1 "id") (get tag2 "id")]
          _ (ls-api-call! :editor.setPropertyNodeTags property-name tags)
          property (ls-api-call! :editor.getProperty property-name)
          node-tags (get property ":logseq.property/classes")]
      (is (= (set node-tags) (set tags)) "property node tags should match the set tags"))))

(deftest insert-node-embed-test
  (testing "insertBlock and appendBlockInPage can create node embeds"
    (let [target-page "plugin-embed-target"
          source-page "plugin-embed-source"]
      (page/new-page target-page)
      (let [target (ls-api-call! :editor.appendBlockInPage target-page "embed target body")
            target-uuid (get target "uuid")]
        (page/new-page source-page)
        (let [inserted (ls-api-call! :editor.insertBlock source-page ""
                                     {:embed target-uuid})
              appended (ls-api-call! :editor.appendBlockInPage source-page ""
                                     {:embed target-page})
              inserted-block (ls-api-call! :editor.getBlock (get inserted "uuid"))
              appended-block (ls-api-call! :editor.getBlock (get appended "uuid"))]
          (is (= target-uuid (get-in inserted-block ["link" "uuid"])))
          (is (string? (get-in appended-block ["link" "uuid"])))
          (w/wait-for ".embed-block")
          (assert/assert-is-visible ".embed-block:has-text('embed target body')"))))))
