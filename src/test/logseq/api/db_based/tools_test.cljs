(ns logseq.api.db-based.tools-test
  (:require [cljs.test :refer [deftest is use-fixtures]]
            [clojure.string :as string]
            [frontend.db.conn :as conn]
            [frontend.test.helper :as test-helper]
            [logseq.api.db-based.tools :as api-tools]
            [logseq.api.test-helper :as api-test]))

(use-fixtures :each {:before api-test/start-plugin-api-db!
                     :after api-test/destroy-plugin-api-db!})

(defn- block-by-title
  [blocks title]
  (first (filter #(= title (:block/title %)) blocks)))

(deftest list-and-get-page-data
  (test-helper/load-test-files
   [{:page {:block/title "Tools Page"}
     :blocks [{:block/title "tools block"}]}])
  (let [db (conn/get-db)
        pages (api-tools/list-pages db {})
        page-data (api-tools/get-page-data db "Tools Page")
        missing (api-tools/get-page-data db "Missing")]
    (is (some #(= "Tools Page" (:block/title %)) pages))
    (is (= "Tools Page" (get-in page-data [:entity :block/title])))
    (is (some #(= "tools block" (:block/title %)) (:blocks page-data)))
    (is (nil? missing))))

(deftest get-page-data-includes-nested-blocks
  (test-helper/load-test-files
   [{:page {:block/title "Nested Tools Page"}
     :blocks [{:block/title "A top"
               :build/children [{:block/title "A child 1"
                                 :build/children [{:block/title "A grandchild"}]}
                                {:block/title "A child 2"}]}
              {:block/title "D top"}]}])
  (let [page-data (api-tools/get-page-data (conn/get-db) "Nested Tools Page")
        blocks (:blocks page-data)
        a-top (block-by-title blocks "A top")
        a-child-1 (block-by-title (:block/children a-top) "A child 1")
        grandchild (block-by-title (:block/children a-child-1) "A grandchild")]
    (is (= #{"A top" "D top"} (set (map :block/title blocks))))
    (is (= #{"A child 1" "A child 2"} (set (map :block/title (:block/children a-top)))))
    (is (= "A grandchild" (:block/title grandchild)))
    (is (string? (:block/uuid grandchild)))
    (is (not (contains? a-top :block/page)))
    (is (not (contains? grandchild :block/page)))))

(deftest build-upsert-nodes-edn-from-add-operations
  (let [db (conn/get-db)
        edn (api-tools/build-upsert-nodes-edn
             db
             [{:operation "add"
               :entityType "page"
               :id "p1"
               :data {:title "Upsert Tools Page"}}
              {:operation "add"
               :entityType "block"
               :data {:title "Upsert Tools Block"
                      :page-id "p1"}}
              {:operation "add"
               :entityType "tag"
               :data {:title "Upsert Tag"}}])]
    (is (= "Upsert Tools Page" (get-in edn [:pages-and-blocks 0 :page :block/title])))
    (is (= "Upsert Tools Block" (get-in edn [:pages-and-blocks 0 :blocks 0 :block/title])))
    (is (some #(= "Upsert Tag" (:block/title %)) (vals (:classes edn))))))

(deftest build-upsert-nodes-edn-rejects-invalid-operations
  (is (thrown-with-msg?
       js/Error
       #"Tool arguments are invalid"
       (api-tools/build-upsert-nodes-edn
        (conn/get-db)
        [{:operation "add" :entityType "block" :data {:title "no page"}}])))
  (is (thrown-with-msg?
       js/Error
       #"isn't supported yet"
       (api-tools/build-upsert-nodes-edn
        (conn/get-db)
        [{:operation "edit"
          :entityType "page"
          :id "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
          :data {:title "Nope"}}])))
  (is (thrown-with-msg?
       js/Error
       #"must be a page uuid or the id of a page added"
       (api-tools/build-upsert-nodes-edn
        (conn/get-db)
        [{:operation "add"
          :entityType "block"
          :data {:title "orphan"
                 :page-id "Some Page Name"}}]))))

(deftest build-upsert-nodes-edn-resolves-uuid-page-ids
  (test-helper/load-test-files
   [{:page {:block/title "Existing Tools Page"}
     :blocks [{:block/title "existing block"}]}])
  (let [db (conn/get-db)
        page (api-tools/get-page-data db "Existing Tools Page")
        page-uuid (str (get-in page [:entity :block/uuid]))
        block-uuid (str (:block/uuid (first (:blocks page))))
        local-id "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
        edn (api-tools/build-upsert-nodes-edn
             db
             [{:operation "add"
               :entityType "page"
               :id local-id
               :data {:title "Local Uuid Page"}}
              {:operation "add"
               :entityType "block"
               :data {:title "local block" :page-id local-id}}
              {:operation "add"
               :entityType "block"
               :data {:title "existing page block" :page-id page-uuid}}])]
    (is (= [{:page {:block/title "Local Uuid Page"}
             :blocks [{:block/title "local block"}]}
            {:page {:block/uuid (uuid page-uuid)}
             :blocks [{:block/title "existing page block"}]}]
           (:pages-and-blocks edn)))
    (is (thrown-with-msg?
         js/Error
         #"is not an existing page"
         (api-tools/build-upsert-nodes-edn
          db
          [{:operation "add"
            :entityType "block"
            :data {:title "bad parent" :page-id block-uuid}}])))))

(defn- load-block-tools-page!
  []
  (test-helper/load-test-files
   [{:page {:block/title "Block Tools Page"}
     :blocks [{:block/title "a"
               :build/children [{:block/title "a1"}]}
              {:block/title "b"}]}]))

(defn- uuid-str
  [entity]
  (str (:block/uuid entity)))

(deftest build-insert-block-tree-rejects-invalid-input
  (load-block-tools-page!)
  (let [db (conn/get-db)
        page (test-helper/find-page-by-title "Block Tools Page")
        a (test-helper/find-block-by-content "a")
        build #(api-tools/build-insert-block-tree db %)]
    (is (thrown-with-msg? js/Error #"targetId \"Block Tools Page\" must be a uuid string"
          (build {:targetId "Block Tools Page" :blocks [{:title "x"}]})))
    (is (thrown-with-msg? js/Error #"doesn't exist"
          (build {:targetId (str (random-uuid)) :blocks [{:title "x"}]})))
    (is (thrown-with-msg? js/Error #"position \"inside\" must be one of"
          (build {:targetId (uuid-str a) :position "inside" :blocks [{:title "x"}]})))
    (is (thrown-with-msg? js/Error #"can't be used with a page or property value target"
          (build {:targetId (uuid-str page) :position "before" :blocks [{:title "x"}]})))
    (is (thrown-with-msg? js/Error #"non-empty arrays"
          (build {:targetId (uuid-str a) :blocks []})))
    (is (thrown-with-msg? js/Error #"non-blank title"
          (build {:targetId (uuid-str a) :blocks [{:title " "}]})))
    (is (thrown-with-msg? js/Error #"is already used"
          (build {:targetId (uuid-str a) :blocks [{:title "x" :uuid (uuid-str a)}]})))
    (let [id (str (random-uuid))]
      (is (thrown-with-msg? js/Error #"is already used"
            (build {:targetId (uuid-str a)
                    :blocks [{:title "x" :uuid id :children [{:title "y" :uuid id}]}]}))))
    (is (thrown-with-msg? js/Error #"doesn't refer to an existing node"
          (build {:targetId (uuid-str a) :blocks [{:title (str "[[" (random-uuid) "]]")}]})))))

(deftest build-move-blocks-rejects-invalid-input
  (load-block-tools-page!)
  (let [db (conn/get-db)
        page (test-helper/find-page-by-title "Block Tools Page")
        a (test-helper/find-block-by-content "a")
        a1 (test-helper/find-block-by-content "a1")
        b (test-helper/find-block-by-content "b")
        build #(api-tools/build-move-blocks db %)]
    (is (thrown-with-msg? js/Error #"non-empty array"
          (build {:blockIds [] :targetId (uuid-str b) :position "after"})))
    (is (thrown-with-msg? js/Error #"must not repeat"
          (build {:blockIds [(uuid-str a) (uuid-str a)] :targetId (uuid-str b) :position "after"})))
    (is (thrown-with-msg? js/Error #"must be one of before, after"
          (build {:blockIds [(uuid-str a)] :targetId (uuid-str b) :position "append"})))
    (is (thrown-with-msg? js/Error #"can't be moved"
          (build {:blockIds [(uuid-str page)] :targetId (uuid-str b) :position "after"})))
    (is (thrown-with-msg? js/Error #"can't be one of blockIds"
          (build {:blockIds [(uuid-str a)] :targetId (uuid-str a) :position "after"})))
    (is (thrown-with-msg? js/Error #"into its own children"
          (build {:blockIds [(uuid-str a)] :targetId (uuid-str a1) :position "after"})))
    (is (thrown-with-msg? js/Error #"can't be used with a page or property value target"
          (build {:blockIds [(uuid-str a)] :targetId (uuid-str page) :position "after"})))
    (is (= {:block-ids [(:block/uuid b)]
            :target-id (:block/uuid a)
            :opts {:relative-position "before"}}
           (build {:blockIds [(uuid-str b)] :targetId (uuid-str a) :position "before"}))
        "keep the requested target until the write transaction")))

(deftest build-insert-block-tree-rejects-pages-that-cannot-be-created
  (load-block-tools-page!)
  (let [db (conn/get-db)
        a (test-helper/find-block-by-content "a")
        build (fn [title]
                (api-tools/build-insert-block-tree db {:targetId (uuid-str a) :blocks [{:title title}]}))]
    (is (thrown-with-msg? js/Error #"\[\[C#\]\] can't be created: Page name can't include"
          (build "Notes on [[C#]]")))
    (is (thrown-with-msg? js/Error #"can't be created: Page name can't include"
          (build "Notes on [[Lang/C#]]")))
    (is (thrown-with-msg? js/Error #"can't be created: Cannot create this page unless all parents are pages"
          (build "[[Task/Sub]]"))
        "Task is a tag")
    (is (identical? db (conn/get-db)) "planning doesn't write to the graph")))

(deftest build-block-tools-reject-what-the-outliner-skips
  (test-helper/load-test-files
   {:properties {:link {:logseq.property/type :url}}
    :pages-and-blocks
    [{:page {:block/title "Guard Page"}
      :blocks [{:block/title "owner"
                :build/properties {:link "https://logseq.com"}}
               {:block/title "plain"}
               {:block/title "area"
                :build/tags [:logseq.class/Comments]
                :build/children [{:block/title "a comment"}]}]}]})
  (let [db (conn/get-db)
        owner (test-helper/find-block-by-content "owner")
        link (:user.property/link owner)
        plain (test-helper/find-block-by-content "plain")
        area (test-helper/find-block-by-content "area")
        a-comment (test-helper/find-block-by-content "a comment")
        insert #(api-tools/build-insert-block-tree db {:targetId (uuid-str %) :blocks [{:title "x"}]})
        move (fn [block target position]
               (api-tools/build-move-blocks db {:blockIds [(uuid-str block)]
                                                :targetId (uuid-str target)
                                                :position position}))]
    (is (thrown-with-msg? js/Error #"can't be inserted here" (insert link)))
    (is (some? (insert owner)) "a block that has a URL value still takes children")
    (is (thrown-with-msg? js/Error #"can't be moved here" (move plain link "first-child")))
    (is (thrown-with-msg? js/Error #"can't be moved here" (move plain area "first-child")))
    (is (thrown-with-msg? js/Error #"can't be moved here" (move plain a-comment "after")))
    (is (thrown-with-msg? js/Error #"can't be moved here" (move a-comment plain "after")))
    (is (some? (move plain area "after")) "next to a comments area is fine")))

(deftest build-insert-block-tree-plans-ref-pages
  (load-block-tools-page!)
  (let [db (conn/get-db)
        page (test-helper/find-page-by-title "Block Tools Page")
        {:keys [pages inserts]} (api-tools/build-insert-block-tree
                                 db
                                 {:targetId (uuid-str page)
                                  :blocks [{:title "[[Block Tools Page]] [[New One]] [[new one]] [[Area/Sub]] #[[Tagged Thing]]"}]})
        block (first (:blocks (first inserts)))
        new-one (some #(when (= "New One" (:title %)) %) pages)
        sub (some #(when (= "Area/Sub" (:title %)) %) pages)]
    (is (= ["New One" "Area" "Area/Sub"] (mapv :title pages))
        "a name is created once and parents come first; an existing page and #[[tag]] are not created")
    (is (= #{[:block/uuid (:block/uuid page)] [:block/uuid (:uuid new-one)] [:block/uuid (:uuid sub)]}
           (set (:block/refs block))))
    (is (string/includes? (:block/title block) "#[[Tagged Thing]]"))
    (is (= {:keep-uuid? true :replace-empty-target? false :outliner-real-op :insert-block-tree}
           (select-keys (:opts (first inserts)) [:keep-uuid? :replace-empty-target? :outliner-real-op])))))

(deftest build-insert-block-tree-keeps-code-as-text
  (load-block-tools-page!)
  (let [db (conn/get-db)
        page (test-helper/find-page-by-title "Block Tools Page")
        build (fn [title]
                (let [{:keys [pages inserts]} (api-tools/build-insert-block-tree
                                               db {:targetId (uuid-str page) :blocks [{:title title}]})
                      block (first (:blocks (first inserts)))]
                  {:pages (mapv :title pages)
                   :title (reduce (fn [s {:keys [title] page-uuid :uuid}]
                                    (string/replace s (str page-uuid) (str "id of " title)))
                                  (:block/title block)
                                  pages)
                   :refs (count (:block/refs block))}))]
    (doseq [title ["Type `[[Example]]` to link a page"
                   "``a ` [[Example]]``"
                   "```clojure\n[[Example]] `x`\n```"
                   "~~~\n[[Example]]\n~~~"
                   "\\\\`[[Example]]`"
                   "\\[[Example]] and \\\\\\[[Example]]"
                   "> ```\n> [[Example]]\n> ```"
                   "```\n> ```\n[[Example]]\n```"
                   "`a | [[Example]]`"
                   "| a | b |\n|---|---|\n| `[[Example]]` | ``[[Example]]`` |"
                   "`[[Block Tools Page]]` and `[[00000000-0000-0000-0000-000000000000]]`"]]
      (is (= {:pages [] :title title :refs 0} (build title)) title))
    (is (= {:pages ["Example"] :title "`[[Example]]` is [[id of Example]], not `[[Example]]`" :refs 1}
           (build "`[[Example]]` is [[Example]], not `[[Example]]`"))
        "the same name is linked outside code only")
    (doseq [[title expected] [["`open [[Example]]" "`open [[id of Example]]"]
                              ["\\`[[Example]]\\`" "\\`[[id of Example]]\\`"]
                              ["\\\\`dir` from [[Example]], then `help`"
                               "\\\\`dir` from [[id of Example]], then `help`"]
                              ["\\\\[[Example]]" "\\\\[[id of Example]]"]
                              ["\\[[Example]] is [[Example]]" "\\[[Example]] is [[id of Example]]"]
                              ["`a\n[[Example]]`" "`a\n[[id of Example]]`"]
                              ["> ```\n> a\n> ```\n> [[Example]]" "> ```\n> a\n> ```\n> [[id of Example]]"]
                              ["> | ` | [[Example]] | ` |" "> | ` | [[id of Example]] | ` |"]
                              ["| a | b | c |\n|---|---|---|\n| ` | [[Example]] | ` |"
                               "| a | b | c |\n|---|---|---|\n| ` | [[id of Example]] | ` |"]
                              ["| ``a | [[Example]]`` |" "| ``a | [[id of Example]]`` |"]
                              ["`a` [[Example]] `b`" "`a` [[id of Example]] `b`"]
                              ["```\na\n```\n[[Example]]" "```\na\n```\n[[id of Example]]"]]]
      (is (= {:pages ["Example"] :title expected :refs 1} (build title))
          "text that isn't code or escaped is linked"))))
