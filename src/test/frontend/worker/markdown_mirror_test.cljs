(ns frontend.worker.markdown-mirror-test
  (:require [cljs.test :refer [async deftest is testing use-fixtures]]
            [clojure.string :as string]
            [datascript.core :as d]
            [frontend.worker.db-listener :as db-listener]
            [frontend.worker.markdown-mirror :as markdown-mirror]
            [frontend.worker.platform :as worker-platform]
            [logseq.db :as ldb]
            [logseq.db.frontend.content :as db-content]
            [logseq.db.test.helper :as db-test]
            [promesa.core :as p]))

(def test-repo "logseq_db_graph-xxx")

(use-fixtures :each
  {:before (fn []
             (markdown-mirror/clear-block-render-cache!))})

(defn- fake-platform
  ([] (fake-platform {:runtime :node}))
  ([env]
   (let [files (atom {})
         writes (atom [])
         deletes (atom [])]
     {:platform {:env env
                 :storage {:read-text! (fn [path]
                                         (p/resolved (get @files path)))
                           :write-text-atomic! (fn [path content]
                                                 (swap! writes conj [path content])
                                                 (swap! files assoc path content)
                                                 (p/resolved nil))
                           :delete-file! (fn [path]
                                           (swap! deletes conj path)
                                           (swap! files dissoc path)
                                           (p/resolved nil))}
                 :broadcast {:post-message! (fn [& _] nil)}}
      :files files
      :writes writes
      :deletes deletes})))

(defn- page-path [path]
  (str (markdown-mirror/repo-mirror-dir test-repo) "/" path))

(defn- page-marker [uuid]
  (str "id:: " uuid))

(defn- js-error
  [message data]
  (let [error (js/Error. message)]
    (doseq [[k v] data]
      (aset error (name k) v))
    error))

(defn- first-block [page]
  (-> page :block/_page first))

(defn- add-child-block!
  [conn page title]
  (d/transact! conn [{:block/uuid (random-uuid)
                      :block/title title
                      :block/page (:db/id page)
                      :block/parent (:db/id page)
                      :block/order "a0"}]))

(defn- <mirror-repo!
  [& args]
  (if-let [f (resolve 'frontend.worker.markdown-mirror/<mirror-repo!)]
    (apply f args)
    (p/resolved ::missing-mirror-repo-fn)))

(deftest replacing-graph-keeps-colliding-mirror-paths-distinct-test
  (async done
    (let [{:keys [platform files]} (fake-platform)
          first-uuid #uuid "11111111-1111-4111-8111-111111111111"
          second-uuid #uuid "22222222-2222-4222-8222-222222222222"
          old-conn (db-test/create-conn-with-blocks
                    [{:page {:block/title "A:B" :block/uuid second-uuid}
                      :blocks [{:block/title "old body"}]}])
          new-conn (db-test/create-conn-with-blocks
                    [{:page {:block/title "A/B" :block/uuid first-uuid}
                      :blocks [{:block/title "first body"}]}
                     {:page {:block/title "A:B" :block/uuid second-uuid}
                      :blocks [{:block/title "second body"}]}])
          edit (fn [conn title]
                 (let [page (d/entity @conn [:block/uuid second-uuid])]
                   (d/transact! conn [[:db/add (:db/id (first-block page)) :block/title title]])))]
      (markdown-mirror/set-enabled! test-repo false)
      (markdown-mirror/set-enabled! test-repo true)
      (-> (p/let [_ (markdown-mirror/<handle-tx-report!
                    test-repo old-conn (edit old-conn "warm index") {:platform platform})
                  _ (markdown-mirror/<mirror-page!
                     test-repo @new-conn (:db/id (d/entity @new-conn [:block/uuid first-uuid]))
                     {:platform platform})
                  first-content (get @files (page-path "pages/A_B.md"))
                  _ (markdown-mirror/<handle-tx-report!
                     test-repo new-conn (edit new-conn "updated second body")
                     {:platform platform :defer? true})
                  _ (markdown-mirror/<flush-repo! test-repo {:platform platform})]
            (is (= first-content (get @files (page-path "pages/A_B.md")))
                "Replacing the graph must not overwrite the other colliding page.")
            (is (some? (get @files (page-path "pages/A_B (2).md")))))
          (p/catch (fn [error] (is false (str error))))
          (p/finally (fn []
                       (markdown-mirror/set-enabled! test-repo false)
                       (done)))))))

(deftest repo-mirror-dir-is-under-mirror-markdown-test
  (is (= "graph-xxx/mirror/markdown"
         (markdown-mirror/repo-mirror-dir test-repo))))

(deftest normalize-file-name-is-cross-platform-and-deterministic-test
  (testing "invalid filesystem characters and path separators are replaced"
    (is (= "A_B_C_D_E_F_G_H"
           (markdown-mirror/normalize-file-stem "A/B\\C:D<E>F\"G|H"))))

  (testing "trailing spaces and dots are removed"
    (is (= "title"
           (markdown-mirror/normalize-file-stem "title.  "))))

  (testing "unicode is normalized before sanitizing"
    (is (= (markdown-mirror/normalize-file-stem "e\u0301")
           (markdown-mirror/normalize-file-stem "\u00e9"))))

  (testing "reserved Windows device names are rejected"
    (is (nil? (markdown-mirror/normalize-file-stem "CON")))
    (is (nil? (markdown-mirror/normalize-file-stem "lpt9")))))

(deftest same-title-pages-write-distinct-stable-friendly-paths-test
  (let [page-uuid-1 #uuid "11111111-1111-4111-8111-111111111111"
        page-uuid-2 #uuid "22222222-2222-4222-8222-222222222222"
        conn (db-test/create-conn-with-blocks
              {:pages-and-blocks [{:page {:block/title "Same Name"
                                           :block/uuid page-uuid-1}
                                   :blocks [{:block/title "first"}]}
                                  {:page {:block/title "Same Name"
                                           :block/uuid page-uuid-2}
                                   :blocks [{:block/title "second"}]}]})
        pages (->> (d/datoms @conn :avet :block/title "Same Name")
                   (map #(d/entity @conn (:e %)))
                   (filter #(nil? (:block/page %)))
                   (sort-by (comp str :block/uuid)))
        paths (mapv #(markdown-mirror/page-relative-path @conn %) pages)]
    (is (= ["pages/Same Name.md"
            "pages/Same Name (2).md"]
           paths))))

(deftest normalized-title-collisions-write-distinct-stable-paths-test
  (let [page-uuid-1 #uuid "11111111-1111-4111-8111-111111111111"
        page-uuid-2 #uuid "22222222-2222-4222-8222-222222222222"
        conn (db-test/create-conn-with-blocks
              {:pages-and-blocks [{:page {:block/title "A/B"
                                           :block/uuid page-uuid-1}
                                   :blocks [{:block/title "first"}]}
                                  {:page {:block/title "A:B"
                                           :block/uuid page-uuid-2}
                                   :blocks [{:block/title "second"}]}]})
        pages (->> ["A/B" "A:B"]
                   (map #(db-test/find-page-by-title @conn %))
                   (sort-by (comp str :block/uuid)))
        paths (mapv #(markdown-mirror/page-relative-path @conn %) pages)]
    (is (= ["pages/A_B.md"
            "pages/A_B (2).md"]
           paths))))

(deftest page-references-remain-wiki-links-test
  (async done
    (let [{:keys [platform files]} (fake-platform)
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "Source"}
                                     :blocks [{:block/title "See [[Foo]]"}]}
                                    {:page {:block/title "Foo"}
                                     :blocks [{:block/title "target"}]}
                                    {:page {:block/title "Foo"}
                                     :blocks [{:block/title "duplicate"}]}]})
          page (db-test/find-page-by-title @conn "Source")]
      (-> (markdown-mirror/<mirror-page! test-repo @conn (:db/id page) {:platform platform})
          (p/then (fn [_]
                    (is (= (str (page-marker (:block/uuid page)) "\n\n"
                                "- See [[Foo]]")
                           (get @files (page-path "pages/Source.md"))))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest affected-page-ids-detects-edited-block-page-test
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks [{:page {:block/title "Page A"}
                                   :blocks [{:block/title "before"}]}]})
        page (db-test/find-page-by-title @conn "Page A")
        block (first-block page)
        tx-report (d/with @conn [{:db/id (:db/id block)
                                  :block/title "after"}])]
    (is (= #{(:db/id page)}
           (markdown-mirror/affected-page-ids tx-report)))))

(deftest affected-page-ids-includes-linking-pages-on-page-rename-test
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks [{:page {:block/title "TargetOld"}
                                   :blocks [{:block/title "target"}]}
                                  {:page {:block/title "Source"}
                                   :blocks [{:block/title "See [[TargetOld]]"}]}]})
        target (db-test/find-page-by-title @conn "TargetOld")
        source (db-test/find-page-by-title @conn "Source")
        tx-report (d/with @conn [{:db/id (:db/id target)
                                  :block/title "TargetNew"
                                  :block/name "targetnew"}])]
    (is (contains? (set (map :db/id (:block/refs (first-block source))))
                   (:db/id target)))
    (is (= #{(:db/id target) (:db/id source)}
           (markdown-mirror/affected-page-ids tx-report)))))

(deftest block-db-id-comments-are-not-written-to-block-lines-test
  (async done
    (let [{:keys [platform files]} (fake-platform)
          page-uuid #uuid "33333333-3333-4333-8333-333333333333"
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "Block Ids"
                                             :block/uuid page-uuid}
                                     :blocks [{:block/title "hello"}
                                              {:block/title "world"}]}]})
          page (db-test/find-page-by-title @conn "Block Ids")]
      (-> (markdown-mirror/<mirror-page! test-repo @conn (:db/id page) {:platform platform})
          (p/then (fn [_]
                    (is (= (str (page-marker page-uuid) "\n\n"
                                "- hello\n"
                                "- world")
                           (get @files (page-path "pages/Block Ids.md"))))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest block-db-id-comments-are-not-written-to-mirror-markdown-test
  (async done
    (let [{:keys [platform files]} (fake-platform)
          page-uuid #uuid "33333333-3333-4333-8333-333333333341"
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "Clean Markdown"
                                             :block/uuid page-uuid}
                                     :blocks [{:block/title "hello"}
                                              {:block/title ""}]}]})
          page (db-test/find-page-by-title @conn "Clean Markdown")]
      (-> (markdown-mirror/<mirror-page! test-repo @conn (:db/id page) {:platform platform})
          (p/then (fn [_]
                    (let [content (get @files (page-path "pages/Clean Markdown.md"))]
                      (is (= (str (page-marker page-uuid) "\n\n"
                                  "- hello\n"
                                  "-")
                             content))
                      (is (not (re-find #"<!--\s*id:" content))))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest multiline-blocks-do-not-render-db-id-comments-test
  (async done
    (let [{:keys [platform files]} (fake-platform)
          page-uuid #uuid "33333333-3333-4333-8333-333333333334"
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "Multiline"
                                             :block/uuid page-uuid}
                                     :blocks [{:block/title "block line1\nblock line2"}]}]})
          page (db-test/find-page-by-title @conn "Multiline")]
      (-> (markdown-mirror/<mirror-page! test-repo @conn (:db/id page) {:platform platform})
          (p/then (fn [_]
                    (is (= (str (page-marker page-uuid) "\n\n"
                                "- block line1\n"
                                "  block line2")
                           (get @files (page-path "pages/Multiline.md"))))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest empty-block-does-not-render-db-id-comment-test
  (async done
    (let [{:keys [platform files]} (fake-platform)
          page-uuid #uuid "33333333-3333-4333-8333-333333333338"
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "Empty"
                                             :block/uuid page-uuid}
                                     :blocks [{:block/title ""}]}]})
          page (db-test/find-page-by-title @conn "Empty")]
      (-> (markdown-mirror/<mirror-page! test-repo @conn (:db/id page) {:platform platform})
          (p/then (fn [_]
                    (is (= (str (page-marker page-uuid) "\n\n"
                                "-")
                           (get @files (page-path "pages/Empty.md"))))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest multiline-markdown-list-lines-do-not-consume-next-block-db-id-test
  (async done
    (let [{:keys [platform files]} (fake-platform)
          page-uuid #uuid "33333333-3333-4333-8333-333333333340"
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "Multiline List"
                                             :block/uuid page-uuid}
                                     :blocks [{:block/title "first line\n- not a child"}
                                              {:block/title "after multiline"}]}]})
          page (db-test/find-page-by-title @conn "Multiline List")]
      (-> (markdown-mirror/<mirror-page! test-repo @conn (:db/id page) {:platform platform})
          (p/then (fn [_]
                    (is (= (str (page-marker page-uuid) "\n\n"
                                "- first line\n"
                                "  - not a child\n"
                                "- after multiline")
                           (get @files (page-path "pages/Multiline List.md"))))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest nested-blocks-do-not-render-db-id-comments-and-preserve-indent-test
  (async done
    (let [{:keys [platform files]} (fake-platform)
          page-uuid #uuid "33333333-3333-4333-8333-333333333335"
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "Nested"
                                             :block/uuid page-uuid}
                                     :blocks [{:block/title "parent"
                                               :build/children [{:block/title "child"}]}]}]})
          page (db-test/find-page-by-title @conn "Nested")]
      (-> (markdown-mirror/<mirror-page! test-repo @conn (:db/id page) {:platform platform})
          (p/then (fn [_]
                    (is (= (str (page-marker page-uuid) "\n\n"
                                "- parent\n"
                                "  - child")
                           (get @files (page-path "pages/Nested.md"))))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest code-blocks-still-render-without-db-id-comments-test
  (async done
    (let [{:keys [platform files]} (fake-platform)
          page-uuid #uuid "33333333-3333-4333-8333-333333333336"
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "Code Mirror"
                                             :block/uuid page-uuid}
                                     :blocks [{:block/title "(println \"hi\")"
                                               :build/tags [:logseq.class/Code-block]
                                               :build/properties {:logseq.property.node/display-type :code
                                                                  :logseq.property.code/lang "clojure"}}
                                              {:block/title "normal"}]}]})
          page (db-test/find-page-by-title @conn "Code Mirror")]
      (-> (markdown-mirror/<mirror-page! test-repo @conn (:db/id page) {:platform platform})
          (p/then (fn [_]
                    (is (= (str (page-marker page-uuid) "\n\n"
                                "- ```clojure\n"
                                "  (println \"hi\")\n"
                                "  ```\n"
                                "- normal")
                           (get @files (page-path "pages/Code Mirror.md"))))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest code-block-markdown-list-lines-do-not-consume-block-db-ids-test
  (async done
    (let [{:keys [platform files]} (fake-platform)
          page-uuid #uuid "33333333-3333-4333-8333-333333333339"
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "Code List"
                                             :block/uuid page-uuid}
                                     :blocks [{:block/title "- not an outline block\n(+ 1 2)"
                                               :build/tags [:logseq.class/Code-block]
                                               :build/properties {:logseq.property.node/display-type :code
                                                                  :logseq.property.code/lang "clojure"}}
                                              {:block/title "after code"}]}]})
          page (db-test/find-page-by-title @conn "Code List")]
      (-> (markdown-mirror/<mirror-page! test-repo @conn (:db/id page) {:platform platform})
          (p/then (fn [_]
                    (is (= (str (page-marker page-uuid) "\n\n"
                                "- ```clojure\n"
                                "  - not an outline block\n"
                                "  (+ 1 2)\n"
                                "  ```\n"
                                "- after code")
                           (get @files (page-path "pages/Code List.md"))))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest property-value-lines-do-not-render-db-id-comments-test
  (async done
    (let [{:keys [platform files]} (fake-platform)
          page-uuid #uuid "33333333-3333-4333-8333-333333333337"
          conn (db-test/create-conn-with-blocks
                {:properties {:user.property/notes {:logseq.property/type :default
                                                    :db/cardinality :db.cardinality/many}}
                 :pages-and-blocks [{:page {:block/title "Properties"
                                             :block/uuid page-uuid}
                                     :blocks [{:block/title "body"
                                               :build/properties {:user.property/notes #{"property value bullet"}}}
                                              {:block/title "after"}]}]})
          page (db-test/find-page-by-title @conn "Properties")]
      (-> (markdown-mirror/<mirror-page! test-repo @conn (:db/id page) {:platform platform})
          (p/then (fn [_]
                    (is (= (str (page-marker page-uuid) "\n\n"
                                "- body\n"
                                "  * notes::\n"
                                "    - property value bullet\n"
                                "- after")
                           (get @files (page-path "pages/Properties.md"))))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest enabled-electron-edit-writes-page-mirror-test
  (async done
    (let [{:keys [platform files writes]} (fake-platform)
          page-uuid #uuid "33333333-3333-4333-8333-333333333333"
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "Page A"
                                             :block/uuid page-uuid}
                                     :blocks [{:block/title "hello"}
                                              {:block/title "world"}]}]})
          page (db-test/find-page-by-title @conn "Page A")]
      (-> (markdown-mirror/<mirror-page! test-repo @conn (:db/id page) {:platform platform})
          (p/then (fn [_]
                    (let [path (page-path "pages/Page A.md")
                          content (str (page-marker page-uuid) "\n\n"
                                       "- hello\n"
                                       "- world")]
                      (is (= content (get @files path)))
                      (is (= [[path content]] @writes)))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest missing-mirror-file-read-still-writes-page-mirror-test
  (async done
    (let [{:keys [platform files writes]} (fake-platform)
          missing-error (js-error "ENOENT: missing mirror file" {:code "ENOENT"})
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "Page A"}
                                     :blocks [{:block/title "hello"}]}]})
          page (db-test/find-page-by-title @conn "Page A")]
      (-> (markdown-mirror/<mirror-page!
           test-repo @conn (:db/id page)
           {:platform (assoc-in platform [:storage :read-text!]
                                (fn [_path] (p/rejected missing-error)))})
          (p/then (fn [_]
                    (let [path (page-path "pages/Page A.md")
                          content (str (page-marker (:block/uuid page)) "\n\n"
                                       "- hello")]
                      (is (= content (get @files path)))
                      (is (= [[path content]] @writes)))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest unexpected-mirror-file-read-error-rejects-page-mirror-test
  (async done
    (let [{:keys [platform writes]} (fake-platform)
          read-error (ex-info "permission denied" {:code :eacces})
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "Page A"}
                                     :blocks [{:block/title "hello"}]}]})
          page (db-test/find-page-by-title @conn "Page A")]
      (-> (markdown-mirror/<mirror-page!
           test-repo @conn (:db/id page)
           {:platform (assoc-in platform [:storage :read-text!]
                                (fn [_path] (p/rejected read-error)))})
          (p/then (fn [_]
                    (is false "Expected mirror write to reject when read fails unexpectedly")))
          (p/catch (fn [error]
                     (is (= read-error error))
                     (is (empty? @writes))))
          (p/finally done)))))

(deftest page-mirror-exports-property-values-test
  (async done
    (let [{:keys [platform files]} (fake-platform)
          conn (db-test/create-conn-with-blocks
                {:properties {:user.property/reproducible-steps {:logseq.property/type :default}
                              :user.property/rating {:logseq.property/type :number}}
                 :pages-and-blocks [{:page {:block/title "Issue"
                                             :build/properties {:user.property/reproducible-steps "Open settings"
                                                                :logseq.property/heading 1}}
                                     :blocks [{:block/title "TODO body"
                                              :build/properties {:logseq.property/status :logseq.property/status.todo
                                                                 :user.property/reproducible-steps "Click mirror"
                                                                 :user.property/rating 5
                                                                 :logseq.property/heading 2}}]}]})
          page (db-test/find-page-by-title @conn "Issue")]
      (-> (markdown-mirror/<mirror-page! test-repo @conn (:db/id page) {:platform platform})
          (p/then (fn [_]
                    (let [content (get @files (page-path "pages/Issue.md"))]
                      (is (= (str (page-marker (:block/uuid page)) "\n"
                                  "* reproducible-steps:: Open settings\n\n"
                                  "- TODO ## TODO body\n"
                                  "  * reproducible-steps:: Click mirror\n"
                                  "  * rating:: 5")
                             content)))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest page-mirror-does-not-encode-background-color-as-highlight-test
  (async done
    (let [{:keys [platform files]} (fake-platform)
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "Highlighted"}
                   :blocks [{:block/title "Highlighted block"
                             :build/properties {:logseq.property/background-color "red"}}]}]})
          page (db-test/find-page-by-title @conn "Highlighted")]
      (-> (markdown-mirror/<mirror-page! test-repo @conn (:db/id page) {:platform platform})
          (p/then (fn [_]
                    (let [content (get @files (page-path "pages/Highlighted.md"))]
                      ;; The :encode-highlight-as-mark? behaviour added for the
                      ;; "Export page" feature must not leak into the
                      ;; markdown-mirror, which shares the same underlying
                      ;; logseq.common.export.file code.
                      (is (not (re-find #"\^\^" content)))
                      (is (= (str (page-marker (:block/uuid page)) "\n\n"
                                  "- Highlighted block")
                             content)))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest page-mirror-preserves-markdown-semantic-block-formatting-test
  (async done
    (let [{:keys [platform files]} (fake-platform)
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "Formats"}
                                     :blocks [{:block/title "Heading block"
                                               :build/properties {:logseq.property/heading 2}}
                                              {:block/title "quote line 1\nquote line 2"
                                               :build/tags [:logseq.class/Quote-block]
                                               :build/properties {:logseq.property.node/display-type :quote}}
                                              {:block/title "(println \"hi\")\n(+ 1 2)"
                                               :build/tags [:logseq.class/Code-block]
                                               :build/properties {:logseq.property.node/display-type :code
                                                                  :logseq.property.code/lang "clojure"}}]}]})
          page (db-test/find-page-by-title @conn "Formats")]
      (-> (markdown-mirror/<mirror-page! test-repo @conn (:db/id page) {:platform platform})
          (p/then (fn [_]
                    (let [content (get @files (page-path "pages/Formats.md"))]
                      (is (= (str (page-marker (:block/uuid page)) "\n\n"
                                  "- ## Heading block\n"
                                  "- > quote line 1\n"
                                  "  > quote line 2\n"
                                  "- ```clojure\n"
                                  "  (println \"hi\")\n"
                                  "  (+ 1 2)\n"
                                  "  ```")
                             content)))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest page-mirror-emits-todo-for-task-with-default-status-test
  (async done
    (let [{:keys [platform files]} (fake-platform)
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "Tasks"}
                                     :blocks [{:block/title "default todo"
                                               :build/tags [:logseq.class/Task]}
                                              {:block/title "doing task"
                                               :build/tags [:logseq.class/Task]
                                               :build/properties {:logseq.property/status :logseq.property/status.doing}}
                                              {:block/title "done task"
                                               :build/tags [:logseq.class/Task]
                                               :build/properties {:logseq.property/status :logseq.property/status.done}}
                                              {:block/title "canceled task"
                                               :build/tags [:logseq.class/Task]
                                               :build/properties {:logseq.property/status :logseq.property/status.canceled}}]}]})
          page (db-test/find-page-by-title @conn "Tasks")
          default-block (db-test/find-block-by-content @conn "default todo")]
      (-> (markdown-mirror/<mirror-page! test-repo @conn (:db/id page) {:platform platform})
          (p/then (fn [_]
                    (is (empty? (d/datoms @conn :eavt (:db/id default-block) :logseq.property/status)))
                    (is (= :logseq.property/status.todo
                           (:db/ident (:logseq.property/status default-block))))
                    (is (= (str (page-marker (:block/uuid page)) "\n\n"
                                "- TODO default todo\n"
                                "- DOING doing task\n"
                                "- DONE done task\n"
                                "- CANCELED canceled task")
                           (get @files (page-path "pages/Tasks.md"))))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest page-mirror-skips-empty-placeholder-status-test
  (async done
    (let [{:keys [platform files]} (fake-platform)
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "Cleared"}
                                     :blocks [{:block/title "cleared status"
                                               :build/tags [:logseq.class/Task]
                                               :build/properties {:logseq.property/status :logseq.property/empty-placeholder}}]}]})
          page (db-test/find-page-by-title @conn "Cleared")]
      (-> (markdown-mirror/<mirror-page! test-repo @conn (:db/id page) {:platform platform})
          (p/then (fn [_]
                    (is (= (str (page-marker (:block/uuid page)) "\n\n"
                                "- cleared status")
                           (get @files (page-path "pages/Cleared.md"))))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest page-mirror-preserves-numbered-list-markers-status-and-tags-test
  (async done
    (let [{:keys [platform files]} (fake-platform)
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "Ordered"}
                                     :blocks [{:block/title "first"
                                               :build/tags [:Project]
                                               :build/properties {:logseq.property/status :logseq.property/status.todo
                                                                  :logseq.property/order-list-type "number"}
                                               :build/children [{:block/title "child"}]}
                                              {:block/title "second"
                                               :build/properties {:logseq.property/order-list-type "number"}}
                                              {:block/title "separator"}
                                              {:block/title "new list"
                                              :build/properties {:logseq.property/order-list-type "number"}}]}]})
          page (db-test/find-page-by-title @conn "Ordered")]
      (-> (markdown-mirror/<mirror-page! test-repo @conn (:db/id page) {:platform platform})
          (p/then (fn [_]
                    (let [content (get @files (page-path "pages/Ordered.md"))]
                      (is (= (str (page-marker (:block/uuid page)) "\n\n"
                                  "1. TODO first #Project\n"
                                  "  - child\n"
                                  "2. second\n"
                                  "- separator\n"
                                  "1. new list")
                             content)))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest page-mirror-does-not-treat-numbered-content-lines-as-blocks-test
  (async done
    (let [{:keys [platform files]} (fake-platform)
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "Numbered Content"}
                                     :blocks [{:block/title "intro\n1. continuation"
                                               :build/tags [:Project]}
                                              {:block/title "1. code line"
                                               :build/tags [:Snippet]
                                               :build/properties {:logseq.property.node/display-type :code}}
                                              {:block/title "second"
                                              :build/tags [:Next]
                                               :build/properties {:logseq.property/status :logseq.property/status.todo}}]}]})
          page (db-test/find-page-by-title @conn "Numbered Content")]
      (-> (markdown-mirror/<mirror-page! test-repo @conn (:db/id page) {:platform platform})
          (p/then (fn [_]
                    (let [content (get @files (page-path "pages/Numbered Content.md"))]
                      (is (= (str (page-marker (:block/uuid page)) "\n\n"
                                  "- intro #Project\n"
                                  "  1. continuation\n"
                                  "- ``` #Snippet\n"
                                  "  1. code line\n"
                                  "  ```\n"
                                  "- TODO second #Next")
                             content)))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest page-mirror-renders-embedded-node-content-and-tags-test
  (async done
    (let [{:keys [platform files]} (fake-platform)
          target-uuid #uuid "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
          embed-uuid #uuid "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "Source"}
                                     :blocks [{:block/title ""
                                               :block/uuid embed-uuid
                                               :build/keep-uuid? true}]}
                                    {:page {:block/title "Target Page"}
                                     :blocks [{:block/title "Target"
                                               :block/uuid target-uuid
                                               :build/keep-uuid? true
                                               :build/tags [:Project]
                                               :build/children [{:block/title "Target child"}]}]}]})
          embed-eid (:db/id (d/entity @conn [:block/uuid embed-uuid]))
          target-eid (:db/id (d/entity @conn [:block/uuid target-uuid]))
          _ (d/transact! conn [{:db/id embed-eid :block/link target-eid}])
          page (db-test/find-page-by-title @conn "Source")]
      (-> (markdown-mirror/<mirror-page! test-repo @conn (:db/id page) {:platform platform})
          (p/then (fn [_]
                    (let [content (get @files (page-path "pages/Source.md"))]
                      (is (= (str (page-marker (:block/uuid page)) "\n\n"
                                  "- Target #Project\n"
                                  "  - Target child")
                             content)))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest page-mirror-exports-default-property-value-children-test
  (async done
    (let [{:keys [platform files]} (fake-platform)
          page-uuid #uuid "33333333-3333-4333-8333-333333333342"
          conn (db-test/create-conn-with-blocks
                {:properties {:user.property/notes {:logseq.property/type :default}}
                 :pages-and-blocks [{:page {:block/title "Text Prop Children"
                                             :block/uuid page-uuid
                                             :build/properties
                                             {:user.property/notes
                                              {:build/property-value :block
                                               :block/title "page value"
                                               :build/children [{:block/title "page value child"}]}}}
                                     :blocks [{:block/title "body"
                                               :build/properties
                                               {:user.property/notes
                                                {:build/property-value :block
                                                 :block/title "block value"
                                                 :build/children
                                                 [{:block/title "child of value"
                                                   :build/children [{:block/title "grandchild"}]}]}}}
                                              {:block/title "after"}]}]})
          page (db-test/find-page-by-title @conn "Text Prop Children")]
      (-> (markdown-mirror/<mirror-page! test-repo @conn (:db/id page) {:platform platform})
          (p/then (fn [_]
                    (is (= (str (page-marker page-uuid) "\n"
                                "* notes::\n"
                                "  - page value\n"
                                "    - page value child\n\n"
                                "- body\n"
                                "  * notes::\n"
                                "    - block value\n"
                                "      - child of value\n"
                                "        - grandchild\n"
                                "- after")
                           (get @files (page-path "pages/Text Prop Children.md"))))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest page-mirror-does-not-export-url-property-value-children-test
  (async done
    (let [{:keys [platform files]} (fake-platform)
          page-uuid #uuid "33333333-3333-4333-8333-333333333343"
          conn (db-test/create-conn-with-blocks
                {:properties {:user.property/website {:logseq.property/type :url}}
                 :pages-and-blocks [{:page {:block/title "Url Prop Children"
                                             :block/uuid page-uuid}
                                     :blocks [{:block/title "body"
                                               :build/properties
                                               {:user.property/website
                                                {:build/property-value :block
                                                 :block/title "https://example.com"
                                                 :build/children [{:block/title "should not appear"}]}}}
                                              {:block/title "after"}]}]})
          page (db-test/find-page-by-title @conn "Url Prop Children")]
      (-> (markdown-mirror/<mirror-page! test-repo @conn (:db/id page) {:platform platform})
          (p/then (fn [_]
                    (let [content (get @files (page-path "pages/Url Prop Children.md"))]
                      (is (= (str (page-marker page-uuid) "\n\n"
                                  "- body\n"
                                  "  * website:: https://example.com\n"
                                  "- after")
                             content))
                      (is (not (re-find #"should not appear" content))))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest page-mirror-exports-page-property-values-test
  (async done
    (let [{:keys [platform files]} (fake-platform)
          conn (db-test/create-conn-with-blocks
                {:properties {:user.property/p1 {:logseq.property/type :default}
                              :user.property/p2 {:logseq.property/type :number}
                              :user.property/p3 {:logseq.property/type :default}}
                 :pages-and-blocks [{:page {:block/title "Page Props"
                                             :build/properties {:user.property/p1 "hello"
                                                                :user.property/p2 1
                                                                :user.property/p3 "Author 1"}}
                                     :blocks [{:block/title "body"}]}]})
          page (db-test/find-page-by-title @conn "Page Props")]
      (-> (markdown-mirror/<mirror-page! test-repo @conn (:db/id page) {:platform platform})
          (p/then (fn [_]
                    (let [content (get @files (page-path "pages/Page Props.md"))]
                      (is (= (str (page-marker (:block/uuid page)) "\n"
                                  "* p1:: hello\n"
                                  "* p2:: 1\n"
                                  "* p3:: Author 1\n\n"
                                  "- body")
                             content)))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest page-mirror-exports-single-value-text-property-on-one-line-test
  (async done
    (let [{:keys [platform files]} (fake-platform)
          conn (db-test/create-conn-with-blocks
                {:properties {:user.property/single {:logseq.property/type :default}
                              :user.property/multiple {:logseq.property/type :default
                                                       :db/cardinality :db.cardinality/many}}
                 :pages-and-blocks [{:page {:block/title "Cardinality"}
                                     :blocks [{:block/title "body"
                                               :build/properties {:user.property/single "some value"
                                                                  :user.property/multiple #{"listed value"}}}]}]})
          page (db-test/find-page-by-title @conn "Cardinality")]
      (-> (markdown-mirror/<mirror-page! test-repo @conn (:db/id page) {:platform platform})
          (p/then (fn [_]
                    (let [content (get @files (page-path "pages/Cardinality.md"))]
                      (is (string/includes? content "* single:: some value")
                          "a property without Multiple values is one property line")
                      (is (string/includes? content "* multiple::\n    - listed value")
                          "a property with Multiple values is a list of value blocks"))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest page-mirror-exports-properties-of-single-text-property-value-test
  (async done
    (let [{:keys [platform files]} (fake-platform)
          conn (db-test/create-conn-with-blocks
                {:properties {:user.property/notes {:logseq.property/type :default}
                              :user.property/rating {:logseq.property/type :number}}
                 :pages-and-blocks [{:page {:block/title "Value Properties"}
                                     :blocks [{:block/title "body"
                                               :build/properties
                                               {:user.property/notes
                                                {:build/property-value :block
                                                 :block/title "Draft"
                                                 :build/properties {:user.property/rating 5}}}}]}]})
          page (db-test/find-page-by-title @conn "Value Properties")]
      (-> (markdown-mirror/<mirror-page! test-repo @conn (:db/id page) {:platform platform})
          (p/then (fn [_]
                    (let [content (get @files (page-path "pages/Value Properties.md"))]
                      (is (string/includes? content "- Draft")
                          "the value of a single-value property is a value block")
                      (is (string/includes? content "rating:: 5")
                          "the properties of the value are exported"))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest page-mirror-exports-node-property-values-as-page-refs-test
  (async done
    (let [{:keys [platform files]} (fake-platform)
          conn (db-test/create-conn-with-blocks
                {:properties {:friend {:logseq.property/type :node}}
                 :pages-and-blocks [{:page {:block/title "Alice"
                                             :build/properties {:friend [:build/page {:block/title "Bob"}]}}
                                     :blocks [{:block/title "knows"}]}
                                    {:page {:block/title "Bob"}}]})
          page (db-test/find-page-by-title @conn "Alice")]
      (-> (markdown-mirror/<mirror-page! test-repo @conn (:db/id page) {:platform platform})
          (p/then (fn [_]
                    (is (= (str (page-marker (:block/uuid page)) "\n"
                                "* friend:: [[Bob]]\n\n"
                                "- knows")
                           (get @files (page-path "pages/Alice.md"))))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest journal-mirror-exports-page-and-block-property-values-test
  (async done
    (let [{:keys [platform files]} (fake-platform)
          conn (db-test/create-conn-with-blocks
                {:properties {:user.property/p1 {:logseq.property/type :default}
                              :user.property/p2 {:logseq.property/type :number}
                              :user.property/p3 {:logseq.property/type :default}}
                 :pages-and-blocks [{:page {:block/title "May 5th, 2026"
                                             :block/name "may 5th, 2026"
                                             :block/journal-day 20260505
                                             :block/tags #{:logseq.class/Journal}
                                             :build/properties {:user.property/p1 "hey"}}
                                     :blocks [{:block/title "TODO hello great test"
                                              :build/properties {:logseq.property/status :logseq.property/status.todo
                                                                 :user.property/p1 "hello"
                                                                 :user.property/p2 1
                                                                 :user.property/p3 "Author 1"}}]}]})
          journal (db-test/find-journal-by-journal-day @conn 20260505)]
      (-> (markdown-mirror/<mirror-page! test-repo @conn (:db/id journal) {:platform platform})
          (p/then (fn [_]
                    (let [content (get @files (page-path "journals/2026_05_05.md"))]
                      (is (= (str (page-marker (:block/uuid journal)) "\n"
                                  "* p1:: hey\n\n"
                                  "- TODO hello great test\n"
                                  "  * p1:: hello\n"
                                  "  * p2:: 1\n"
                                  "  * p3:: Author 1")
                             content)))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest full-regeneration-preserves-sequential-property-order-test
  (async done
    (let [{:keys [platform files]} (fake-platform)
          conn (db-test/create-conn-with-blocks
                {:properties {:user.property/summary {:logseq.property/type :any}}
                 :pages-and-blocks [{:page {:block/title "Imported"}
                                     :blocks [{:block/title "body"}]}]})
          page (db-test/find-page-by-title @conn "Imported")]
      (d/transact! conn [[:db/add (:db/id page) :user.property/summary ["zulu" "alpha"]]])
      (-> (markdown-mirror/<mirror-repo! test-repo @conn {:platform platform})
          (p/then (fn [result]
                    (is (= :completed (:status result)))
                    (is (= (str (page-marker (:block/uuid page)) "\n"
                                "* summary:: zulu, alpha\n\n"
                                "- body")
                           (get @files (page-path "pages/Imported.md"))))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest full-regeneration-writes-existing-non-built-in-non-property-pages-test
  (async done
    (let [{:keys [platform files]} (fake-platform)
          conn (db-test/create-conn-with-blocks
                {:properties {:rating {:logseq.property/type :default}}
                 :pages-and-blocks [{:page {:block/title "Page A"}
                                     :blocks [{:block/title "alpha"}]}
                                    {:page {:block/title "Journal"
                                            :block/journal-day 20240508
                                            :block/tags #{:logseq.class/Journal}}
                                     :blocks [{:block/title "journal"}]}
                                    {:page {:block/title "Built In"
                                            :build/properties {:logseq.property/built-in? true}}
                                     :blocks [{:block/title "system"}]}
                                    {:page {:block/title "Project"
                                            :block/tags #{:logseq.class/Tag}
                                            :db/ident :user.class/Project}
                                     :blocks [{:block/title "class"}]}
                                    {:page {:block/title "rating"
                                            :block/tags #{:logseq.class/Property}
                                            :db/ident :user.property/rating}
                                     :blocks [{:block/title "property"}]}]})]
      (-> (<mirror-repo! test-repo @conn {:platform platform})
          (p/then (fn [result]
                    (is (not= ::missing-mirror-repo-fn result))
                    (let [page-a (db-test/find-page-by-title @conn "Page A")
                          journal (db-test/find-journal-by-journal-day @conn 20240508)
                          project (db-test/find-page-by-title @conn "Project")]
                      (is (= (str (page-marker (:block/uuid page-a)) "\n\n"
                                  "- alpha")
                             (get @files (page-path "pages/Page A.md"))))
                      (is (= (str (page-marker (:block/uuid journal)) "\n\n"
                                  "- journal")
                             (get @files (page-path "journals/2024_05_08.md"))))
                      (is (= (str (page-marker (:block/uuid project)) "\n\n"
                                  "- class")
                             (get @files (page-path "pages/Project.md")))))
                    (is (nil? (get @files (page-path "pages/Built In.md"))))
                    (is (nil? (get @files (page-path "pages/rating.md"))))
                    (is (nil? (get @files (page-path "pages/Library.md"))))
                    (is (nil? (get @files (page-path "pages/Quick add.md"))))
                    (let [contents (db-test/find-page-by-title @conn "Contents")]
                      (is (true? (ldb/built-in? contents)))
                      (is (some? (get @files (page-path "pages/Contents.md")))))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest electron-browser-worker-runtime-is-supported-test
  (async done
    (let [{:keys [platform files]} (fake-platform {:runtime :browser
                                                   :owner-source :electron})
          page-uuid #uuid "88888888-8888-4888-8888-888888888888"
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "Page A"
                                             :block/uuid page-uuid}
                                     :blocks [{:block/title "desktop"}]}]})
          page (db-test/find-page-by-title @conn "Page A")]
      (-> (markdown-mirror/<mirror-page! test-repo @conn (:db/id page) {:platform platform})
          (p/then (fn [_]
                    (is (= (str (page-marker page-uuid) "\n\n"
                                "- desktop")
                           (get @files (page-path "pages/Page A.md"))))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest non-electron-browser-runtime-is-skipped-test
  (async done
    (let [{:keys [platform writes]} (fake-platform {:runtime :browser
                                                    :owner-source :browser})
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "Page A"}
                                     :blocks [{:block/title "web"}]}]})
          page (db-test/find-page-by-title @conn "Page A")]
      (-> (markdown-mirror/<mirror-page! test-repo @conn (:db/id page) {:platform platform})
          (p/then (fn [result]
                    (is (= :skipped (:status result)))
                    (is (= :unsupported-runtime (:reason result)))
                    (is (empty? @writes))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest enabled-electron-edit-writes-journal-mirror-test
  (async done
    (let [{:keys [platform files]} (fake-platform)
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:build/journal 20240506}
                                     :blocks [{:block/title "journal item"}]}]})
          journal (db-test/find-journal-by-journal-day @conn 20240506)]
      (-> (markdown-mirror/<mirror-page! test-repo @conn (:db/id journal) {:platform platform})
          (p/then (fn [_]
                    (is (= (str (page-marker (:block/uuid journal)) "\n\n"
                                "- journal item")
                           (get @files (page-path "journals/2024_05_06.md"))))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest disabled-setting-does-not-write-mirror-test
  (async done
    (let [{:keys [platform writes]} (fake-platform)
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "Page A"}
                                     :blocks [{:block/title "before"}]}]})
          page (db-test/find-page-by-title @conn "Page A")
          block (first-block page)
          tx-report (d/with @conn [{:db/id (:db/id block)
                                    :block/title "after"}])]
      (markdown-mirror/set-enabled! test-repo false)
      (-> (markdown-mirror/<handle-tx-report! test-repo conn tx-report {:platform platform})
          (p/then (fn [_]
                    (is (empty? @writes))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest db-listener-transact-writes-updated-page-mirror-test
  (async done
    (let [{:keys [platform files]} (fake-platform)
          page-uuid #uuid "33333333-3333-4333-8333-333333333334"
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "Page A"
                                             :block/uuid page-uuid}
                                     :blocks [{:block/title "before"}]}]})
          page (db-test/find-page-by-title @conn "Page A")
          block (first-block page)]
      (markdown-mirror/set-enabled! test-repo true)
      (db-listener/listen-db-changes! test-repo conn :handler-keys [:markdown-mirror])
      (-> (markdown-mirror/<mirror-page! test-repo @conn (:db/id page) {:platform platform})
          (p/then (fn [_]
                    (with-redefs [worker-platform/current (constantly platform)]
                      (ldb/transact! conn [{:db/id (:db/id block)
                                            :block/title "after"}] {:outliner-op :save-block}))
                    (markdown-mirror/<flush-repo! test-repo {:platform platform})))
          (p/then (fn [_]
                    (is (= (str (page-marker page-uuid) "\n\n"
                                "- after")
                           (get @files (page-path "pages/Page A.md"))))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest disabling-setting-drops-queued-mirror-work-test
  (async done
    (let [{:keys [platform writes]} (fake-platform)
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "Page A"}
                                     :blocks [{:block/title "before"}]}]})
          page (db-test/find-page-by-title @conn "Page A")
          block (first-block page)
          tx-report (d/with @conn [{:db/id (:db/id block)
                                    :block/title "after"}])]
      (markdown-mirror/set-enabled! test-repo true)
      (-> (p/let [_ (markdown-mirror/<handle-tx-report! test-repo conn tx-report {:platform platform
                                                                                   :defer? true})
                  _ (markdown-mirror/set-enabled! test-repo false)
                  _ (markdown-mirror/<flush-repo! test-repo {:platform platform})]
            (is (empty? @writes)))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest repeated-edits-coalesce-to-latest-content-test
  (async done
    (let [{:keys [platform writes]} (fake-platform)
          page-uuid #uuid "44444444-4444-4444-8444-444444444444"
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "Page A"
                                             :block/uuid page-uuid}
                                     :blocks [{:block/title "before"}]}]})
          page (db-test/find-page-by-title @conn "Page A")
          block (first-block page)
          tx-report-1 (d/with @conn [{:db/id (:db/id block)
                                      :block/title "middle"}])
          _ (d/reset-conn! conn (:db-after tx-report-1))
          tx-report-2 (d/with @conn [{:db/id (:db/id block)
                                      :block/title "latest"}])]
      (markdown-mirror/set-enabled! test-repo true)
      (-> (p/let [_ (markdown-mirror/<handle-tx-report! test-repo conn tx-report-1 {:platform platform
                                                                                     :defer? true})
                  _ (markdown-mirror/<handle-tx-report! test-repo conn tx-report-2 {:platform platform
                                                                                     :defer? true})
                  _ (markdown-mirror/<flush-repo! test-repo {:platform platform})]
            (is (= [[(page-path "pages/Page A.md")
                     (str (page-marker page-uuid) "\n\n"
                          "- latest")]]
                   @writes)))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest rename-removes-old-mirror-path-test
  (async done
    (let [{:keys [platform files deletes]} (fake-platform)
          page-uuid #uuid "55555555-5555-4555-8555-555555555555"
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "Old Name"
                                             :block/uuid page-uuid}
                                     :blocks [{:block/title "body"}]}]})
          page (db-test/find-page-by-title @conn "Old Name")
          old-path (page-path "pages/Old Name.md")
          _ (swap! files assoc old-path (str (page-marker page-uuid) "\n\n"
                                             "- body"))
          tx-report (d/with @conn [{:db/id (:db/id page)
                                    :block/title "New Name"
                                    :block/name "new name"}])
          _ (d/reset-conn! conn (:db-after tx-report))]
      (markdown-mirror/set-enabled! test-repo true)
      (-> (markdown-mirror/<handle-tx-report! test-repo conn tx-report {:platform platform})
          (p/then (fn [_]
                    (is (= [old-path] @deletes))
                    (is (= (str (page-marker page-uuid) "\n\n"
                                "- body")
                           (get @files (page-path "pages/New Name.md"))))
                    (is (nil? (get @files old-path)))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest rename-updates-linking-page-mirror-test
  (async done
    (let [{:keys [platform files]} (fake-platform)
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "TargetOld"}
                                     :blocks [{:block/title "target"}]}
                                    {:page {:block/title "Source"}
                                     :blocks [{:block/title "See [[TargetOld]]"}]}]})
          source (db-test/find-page-by-title @conn "Source")
          target (db-test/find-page-by-title @conn "TargetOld")]
      (markdown-mirror/set-enabled! test-repo true)
      (-> (markdown-mirror/<mirror-page! test-repo @conn (:db/id source) {:platform platform})
          (p/then (fn [_]
                    (is (= (str (page-marker (:block/uuid source)) "\n\n"
                                "- See [[TargetOld]]")
                           (get @files (page-path "pages/Source.md"))))
                    (let [tx-report (d/with @conn [{:db/id (:db/id target)
                                                    :block/title "TargetNew"
                                                    :block/name "targetnew"}])
                          _ (d/reset-conn! conn (:db-after tx-report))]
                      (markdown-mirror/<handle-tx-report! test-repo conn tx-report {:platform platform}))))
          (p/then (fn [_]
                    (let [content (get @files (page-path "pages/Source.md"))]
                      (is (= (str (page-marker (:block/uuid source)) "\n\n"
                                  "- See [[TargetNew]]")
                             content))
                      (is (not (re-find #"\[\[TargetOld\]\]" content))))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest rename-with-unchanged-content-removes-old-mirror-path-test
  (async done
    (let [{:keys [platform files deletes]} (fake-platform)
          page-uuid #uuid "55555555-5555-4555-8555-555555555556"
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "Old Name2"
                                             :block/uuid page-uuid}
                                     :blocks [{:block/title "body"}]}]})
          page (db-test/find-page-by-title @conn "Old Name2")
          old-path (page-path "pages/Old Name2.md")
          new-path (page-path "pages/New Name2.md")
          content (str (page-marker page-uuid) "\n\n"
                       "- body")
          ;; pre-populate both old and new paths with same content
          _ (swap! files assoc old-path content)
          _ (swap! files assoc new-path content)
          tx-report (d/with @conn [{:db/id (:db/id page)
                                    :block/title "New Name2"
                                    :block/name "new name2"}])
          _ (d/reset-conn! conn (:db-after tx-report))]
      (markdown-mirror/set-enabled! test-repo true)
      (-> (markdown-mirror/<handle-tx-report! test-repo conn tx-report {:platform platform})
          (p/then (fn [_]
                    ;; old-path must be cleaned up even though new-path was unchanged
                    (is (= [old-path] @deletes))
                    (is (nil? (get @files old-path)))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest delete-removes-mirror-file-test
  (async done
    (let [{:keys [platform files deletes writes]} (fake-platform)
          page-uuid #uuid "66666666-6666-4666-8666-666666666666"
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "Delete Me"
                                             :block/uuid page-uuid}
                                     :blocks [{:block/title "body"}]}]})
          page (db-test/find-page-by-title @conn "Delete Me")
          old-path (page-path "pages/Delete Me.md")
          _ (swap! files assoc old-path (str (page-marker page-uuid) "\n\n"
                                             "- body"))
          tx-report (d/with @conn [[:db/retractEntity (:db/id page)]])
          _ (d/reset-conn! conn (:db-after tx-report))]
      (markdown-mirror/set-enabled! test-repo true)
      (-> (markdown-mirror/<handle-tx-report! test-repo conn tx-report {:platform platform})
          (p/then (fn [_]
                    (is (= [old-path] @deletes))
                    (is (empty? @writes))
                    (is (nil? (get @files old-path)))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest unchanged-content-skips-write-test
  (async done
    (let [{:keys [platform files writes]} (fake-platform)
          page-uuid #uuid "77777777-7777-4777-8777-777777777777"
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "Page A"
                                             :block/uuid page-uuid}
                                     :blocks [{:block/title "same"}]}]})
          page (db-test/find-page-by-title @conn "Page A")
          path (page-path "pages/Page A.md")
          _ (swap! files assoc path (str (page-marker page-uuid) "\n\n"
                                         "- same"))]
      (-> (markdown-mirror/<mirror-page! test-repo @conn (:db/id page) {:platform platform})
          (p/then (fn [_]
                    (is (empty? @writes))
                    (is (= (str (page-marker page-uuid) "\n\n"
                                "- same")
                           (get @files path)))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest windows-reserved-journal-filename-fails-with-diagnostic-test
  (async done
    (let [{:keys [platform writes]} (fake-platform)
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "CON"
                                             :block/name "con"
                                             :block/journal-day 20240507
                                             :block/tags #{:logseq.class/Journal}}
                                     :blocks [{:block/title "journal"}]}]})
          journal (db-test/find-journal-by-journal-day @conn 20240507)]
      (-> (markdown-mirror/<mirror-page! test-repo @conn (:db/id journal) {:platform platform
                                                                           :journal-file-stem-fn (constantly "CON")})
          (p/then (fn [result]
                    (is (= :error (:status result)))
                    (is (= :invalid-file-name (:reason result)))
                    (is (empty? @writes))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest duplicate-journal-day-fails-without-overwrite-test
  (async done
    (let [{:keys [platform writes]} (fake-platform)
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "May 7th, 2024"
                                             :block/name "may 7th, 2024"
                                             :block/journal-day 20240507
                                             :block/tags #{:logseq.class/Journal}}
                                     :blocks [{:block/title "first"}]}
                                    {:page {:block/title "May 07, 2024"
                                             :block/name "may 07, 2024"
                                             :block/journal-day 20240507
                                             :block/tags #{:logseq.class/Journal}}
                                     :blocks [{:block/title "second"}]}]})
          journal (db-test/find-journal-by-journal-day @conn 20240507)]
      (-> (markdown-mirror/<mirror-page! test-repo @conn (:db/id journal) {:platform platform})
          (p/then (fn [result]
                    (is (= :error (:status result)))
                    (is (= :duplicate-journal-day (:reason result)))
                    (is (empty? @writes))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest contents-page-is-mirrored-despite-built-in-flag-test
  (async done
    (let [{:keys [platform files writes]} (fake-platform)
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "Page A"}
                                     :blocks [{:block/title "alpha"}]}]})
          contents (db-test/find-page-by-title @conn "Contents")
          _ (add-child-block! conn contents "sidebar notes")]
      (is (true? (ldb/built-in? contents)))
      (is (false? (ldb/hidden? contents)))
      (-> (markdown-mirror/<mirror-page! test-repo @conn (:db/id contents) {:platform platform})
          (p/then (fn [result]
                    (let [path (page-path "pages/Contents.md")
                          content (str (page-marker (:block/uuid contents)) "\n\n"
                                       "- sidebar notes")]
                      (is (= :written (:status result)))
                      (is (= content (get @files path)))
                      (is (= [[path content]] @writes)))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest internal-built-in-and-hidden-pages-are-not-mirrored-test
  (async done
    (let [{:keys [platform files writes]} (fake-platform)
          conn (db-test/create-conn-with-blocks
                {:properties {:rating {:logseq.property/type :default}}
                 :pages-and-blocks [{:page {:block/title "Hidden User"
                                            :build/properties {:logseq.property/hide? true}}
                                     :blocks [{:block/title "secret"}]}]})
          library (db-test/find-page-by-title @conn "Library")
          quick-add (db-test/find-page-by-title @conn "Quick add")
          recycle (db-test/find-page-by-title @conn "Recycle")
          hidden-user (db-test/find-page-by-title @conn "Hidden User")
          rating (db-test/find-page-by-title @conn "rating")]
      (is (true? (ldb/built-in? library)))
      (is (true? (ldb/built-in? quick-add)))
      (is (true? (ldb/hidden? quick-add)))
      (is (true? (ldb/hidden? recycle)))
      (is (true? (ldb/hidden? hidden-user)))
      (is (true? (ldb/property? rating)))
      (-> (p/all [(markdown-mirror/<mirror-page! test-repo @conn (:db/id library) {:platform platform})
                  (markdown-mirror/<mirror-page! test-repo @conn (:db/id quick-add) {:platform platform})
                  (markdown-mirror/<mirror-page! test-repo @conn (:db/id recycle) {:platform platform})
                  (markdown-mirror/<mirror-page! test-repo @conn (:db/id hidden-user) {:platform platform})
                  (markdown-mirror/<mirror-page! test-repo @conn (:db/id rating) {:platform platform})])
          (p/then (fn [results]
                    (is (every? (fn [result]
                                  (and (= :skipped (:status result))
                                       (= :excluded-page (:reason result))))
                                results))
                    (is (empty? @writes))
                    (is (nil? (get @files (page-path "pages/Library.md"))))
                    (is (nil? (get @files (page-path "pages/Quick add.md"))))
                    (is (nil? (get @files (page-path "pages/Recycle.md"))))
                    (is (nil? (get @files (page-path "pages/Hidden User.md"))))
                    (is (nil? (get @files (page-path "pages/rating.md"))))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest contents-page-edit-updates-mirror-without-deleting-test
  (async done
    (let [{:keys [platform files deletes]} (fake-platform)
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "Page A"}
                                     :blocks [{:block/title "alpha"}]}]})
          contents (db-test/find-page-by-title @conn "Contents")
          _ (add-child-block! conn contents "before")
          block (db-test/find-block-by-content @conn "before")
          path (page-path "pages/Contents.md")
          _ (swap! files assoc path (str (page-marker (:block/uuid contents)) "\n\n"
                                         "- before"))
          tx-report (d/with @conn [{:db/id (:db/id block)
                                    :block/title "after"}])
          _ (d/reset-conn! conn (:db-after tx-report))]
      (markdown-mirror/set-enabled! test-repo true)
      (-> (markdown-mirror/<handle-tx-report! test-repo conn tx-report {:platform platform})
          (p/then (fn [_]
                    (is (empty? @deletes))
                    (is (= (str (page-marker (:block/uuid contents)) "\n\n"
                                "- after")
                           (get @files path)))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest unrelated-page-tx-does-not-delete-contents-mirror-test
  (async done
    (let [{:keys [platform files deletes]} (fake-platform)
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "Page A"}
                                     :blocks [{:block/title "before"}]}]})
          contents (db-test/find-page-by-title @conn "Contents")
          page (db-test/find-page-by-title @conn "Page A")
          block (first-block page)
          contents-path (page-path "pages/Contents.md")
          contents-content (str (page-marker (:block/uuid contents)) "\n\n"
                                "- sidebar notes")
          _ (swap! files assoc contents-path contents-content)
          tx-report (d/with @conn [{:db/id (:db/id block)
                                    :block/title "after"}])]
      (markdown-mirror/set-enabled! test-repo true)
      (-> (markdown-mirror/<handle-tx-report! test-repo conn tx-report {:platform platform})
          (p/then (fn [_]
                    (is (not (some #{contents-path} @deletes)))
                    (is (= contents-content (get @files contents-path)))))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally done)))))

(defn- <count-update-block-content-calls
  [f]
  (let [calls (atom 0)
        original db-content/update-block-content]
    (set! db-content/update-block-content
          (fn [& args]
            (swap! calls inc)
            (apply original args)))
    (-> (p/let [content (f)]
          {:content content :calls @calls})
        (p/finally #(set! db-content/update-block-content original)))))

(defn- evict-tx!
  [repo _conn tx-report]
  (markdown-mirror/evict-block-render-cache!
   repo
   (:db-after tx-report)
   (:db-before tx-report)
   (:tx-data tx-report)))

(defn- <assert-incremental-matches-full
  [repo conn page message]
  (p/let [incremental (markdown-mirror/<render-page-content
                       repo @conn page {})
          full (markdown-mirror/render-page-content-full @conn page {})]
    (is (= full incremental) message)
    incremental))

(deftest incremental-page-render-matches-full-across-edits-test
  (async done
    (let [target-uuid #uuid "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaa01"
          embed-uuid #uuid "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbb01"
          nested-uuid #uuid "cccccccc-cccc-4ccc-8ccc-cccccccccc01"
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "TargetOld"}
                   :blocks [{:block/title "Target"
                             :block/uuid target-uuid
                             :build/keep-uuid? true
                             :build/children [{:block/title "Target child"}]}]}
                  {:page {:block/title "Source"}
                   :blocks [{:block/title "See [[TargetOld]]"}
                            {:block/title "parent"
                             :block/uuid nested-uuid
                             :build/keep-uuid? true
                             :build/children [{:block/title "child a"}
                                              {:block/title "child b"}]}
                            {:block/title ""
                             :block/uuid embed-uuid
                             :build/keep-uuid? true}
                            {:block/title "tail"}]}]})
          _ (d/transact! conn [{:db/id (:db/id (d/entity @conn [:block/uuid embed-uuid]))
                                :block/link (:db/id (d/entity @conn [:block/uuid target-uuid]))}])
          page (db-test/find-page-by-title @conn "Source")
          target-page (db-test/find-page-by-title @conn "TargetOld")
          child-a (db-test/find-block-by-content @conn "child a")
          tail (db-test/find-block-by-content @conn "tail")
          parent (d/entity @conn [:block/uuid nested-uuid])]
      (markdown-mirror/clear-block-render-cache! test-repo)
      (-> (p/let [_ (<assert-incremental-matches-full
                     test-repo conn page "initial incremental render matches full")
                  ;; Edit a nested child
                  _ (evict-tx! test-repo conn
                               (d/transact! conn [{:db/id (:db/id child-a) :block/title "child a edited"}]))
                  _ (<assert-incremental-matches-full
                     test-repo conn page "edit of nested child matches full")
                  ;; Edit the referenced page title
                  _ (evict-tx! test-repo conn
                               (d/transact! conn [{:db/id (:db/id target-page)
                                                   :block/title "TargetNew"
                                                   :block/name "targetnew"}]))
                  _ (<assert-incremental-matches-full
                     test-repo conn page "referenced page rename matches full")
                  ;; Edit the embedded block
                  _ (evict-tx! test-repo conn
                               (d/transact! conn [{:db/id (:db/id (d/entity @conn [:block/uuid target-uuid]))
                                                   :block/title "Target edited"}]))
                  _ (<assert-incremental-matches-full
                     test-repo conn page "embedded block edit matches full")
                  ;; Move tail under parent
                  _ (evict-tx! test-repo conn
                               (d/transact! conn [{:db/id (:db/id tail)
                                                   :block/parent (:db/id parent)
                                                   :block/order "a9"}]))
                  _ (<assert-incremental-matches-full
                     test-repo conn page "block move matches full")
                  ;; Move nested child b to a different parent so the old
                  ;; parent's assembled cache is evicted from db-before.
                  child-b (db-test/find-block-by-content @conn "child b")
                  _ (evict-tx! test-repo conn
                               (d/transact! conn [{:db/id (:db/id child-b)
                                                   :block/parent (:db/id tail)
                                                   :block/order "a0"}]))
                  _ (<assert-incremental-matches-full
                     test-repo conn page "move between parents matches full")
                  ;; Collapse does not change mirrored markdown
                  _ (evict-tx! test-repo conn
                               (d/transact! conn [{:db/id (:db/id parent)
                                                   :block/collapsed? true}]))
                  _ (<assert-incremental-matches-full
                     test-repo conn page "collapse matches full")
                  ;; Delete a child
                  _ (evict-tx! test-repo conn
                               (d/transact! conn [[:db/retractEntity (:db/id child-a)]]))
                  _ (<assert-incremental-matches-full
                     test-repo conn page "delete matches full")
                  ;; Rename the source page itself
                  _ (evict-tx! test-repo conn
                               (d/transact! conn [{:db/id (:db/id page)
                                                   :block/title "Source Renamed"
                                                   :block/name "source renamed"}]))
                  renamed (d/entity @conn (:db/id page))
                  _ (<assert-incremental-matches-full
                     test-repo conn renamed "page rename matches full")]
            (is (string/includes?
                 (markdown-mirror/render-page-content-full @conn renamed {})
                 "See [[TargetNew]]"))
            (is (string/includes?
                 (markdown-mirror/render-page-content-full @conn renamed {})
                 "Target edited")))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally (fn []
                       (markdown-mirror/clear-block-render-cache! test-repo)
                       (done)))))))

(deftest incremental-render-invalidates-properties-embeds-and-options-test
  (async done
    (let [block-a-uuid #uuid "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaa03"
          block-b-uuid #uuid "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbb03"
          conn (db-test/create-conn-with-blocks
                {:properties {:user.property/notes {:logseq.property/type :default}
                              :user.property/priority {:logseq.property/type :number}}
                 :pages-and-blocks
                 [{:page {:block/title "Props Page"
                          :build/properties
                          {:user.property/notes
                           {:build/property-value :block
                            :block/title "old notes"}}}
                   :blocks [{:block/title "has prop"
                             :build/properties {:user.property/priority 1}}
                            {:block/title "other"}]}
                  {:page {:block/title "Embed A"}
                   :blocks [{:block/title "A"
                             :block/uuid block-a-uuid
                             :build/keep-uuid? true}]}
                  {:page {:block/title "Embed B"}
                   :blocks [{:block/title "B"
                             :block/uuid block-b-uuid
                             :build/keep-uuid? true
                             :build/children [{:block/title "B child"}]}]}]})
          _ (d/transact! conn [{:db/id (:db/id (d/entity @conn [:block/uuid block-a-uuid]))
                                :block/link (:db/id (d/entity @conn [:block/uuid block-b-uuid]))}
                               {:db/id (:db/id (d/entity @conn [:block/uuid block-b-uuid]))
                                :block/link (:db/id (d/entity @conn [:block/uuid block-a-uuid]))}])
          props-page (db-test/find-page-by-title @conn "Props Page")
          embed-a (db-test/find-page-by-title @conn "Embed A")
          embed-b (db-test/find-page-by-title @conn "Embed B")
          notes-value (db-test/find-block-by-content @conn "old notes")
          other (db-test/find-block-by-content @conn "other")
          priority (d/entity @conn :user.property/priority)]
      (markdown-mirror/clear-block-render-cache! test-repo)
      (-> (p/let [_ (<assert-incremental-matches-full
                     test-repo conn props-page "initial properties page matches full")
                  _ (evict-tx! test-repo conn
                               (d/transact! conn [{:db/id (:db/id notes-value)
                                                   :block/title "new notes"}]))
                  _ (<assert-incremental-matches-full
                     test-repo conn props-page "edited page property value matches full")
                  edited-props (markdown-mirror/render-page-content-full @conn props-page {})
                  _ (is (string/includes? edited-props "new notes"))
                  _ (evict-tx! test-repo conn
                               (d/transact! conn [{:db/id (:db/id priority)
                                                   :block/title "urgency"
                                                   :block/name "urgency"}]))
                  _ (evict-tx! test-repo conn
                               (d/transact! conn [{:db/id (:db/id other)
                                                   :block/title "other edited"}]))
                  _ (<assert-incremental-matches-full
                     test-repo conn props-page "property rename then unrelated edit matches full")
                  renamed-props (markdown-mirror/render-page-content-full @conn props-page {})
                  _ (is (string/includes? renamed-props "urgency"))
                  _ (is (not (string/includes? renamed-props "priority::")))
                  _ (<assert-incremental-matches-full
                     test-repo conn embed-a "cyclic embed A matches full")
                  _ (<assert-incremental-matches-full
                     test-repo conn embed-b "cyclic embed B matches full")
                  _ (<assert-incremental-matches-full
                     test-repo conn embed-a "cyclic embed A still matches after B was cached")
                  four-space {:export-bullet-indentation "    "}
                  indented (markdown-mirror/<render-page-content
                            test-repo @conn embed-b four-space)
                  indented-full (markdown-mirror/render-page-content-full
                                 @conn embed-b four-space)]
            (is (= indented-full indented)
                "changing export indentation invalidates cached output"))
          (p/catch (fn [e] (is false (str "unexpected error: " e))))
          (p/finally (fn []
                       (markdown-mirror/clear-block-render-cache! test-repo)
                       (done)))))))

(deftest large-page-single-block-edit-is-incremental-test
  (async done
    (let [nested-n 200
          top-n 800
          target-uuid #uuid "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaa02"
          embed-uuid #uuid "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbb02"
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "RefTarget"}
                   :blocks [{:block/title "embedded target"
                             :block/uuid target-uuid
                             :build/keep-uuid? true
                             :build/children [{:block/title "embedded child"}]}]}
                  {:page {:block/title "Large Page"}
                   :blocks (into [{:block/title ""
                                   :block/uuid embed-uuid
                                   :build/keep-uuid? true}
                                  {:block/title "parent"
                                   :build/children
                                   (mapv (fn [i] {:block/title (str "nested " i)})
                                         (range nested-n))}]
                                 (mapv (fn [i]
                                         {:block/title (if (zero? (mod i 11))
                                                         (str "see [[RefTarget]] " i)
                                                         (str "block " i))})
                                       (range top-n)))}]})
          _ (d/transact! conn [{:db/id (:db/id (d/entity @conn [:block/uuid embed-uuid]))
                                :block/link (:db/id (d/entity @conn [:block/uuid target-uuid]))}])
          page (db-test/find-page-by-title @conn "Large Page")
          edit-block (db-test/find-block-by-content @conn "block 3")
          block-count (+ top-n nested-n 3)]
      (-> (p/let [initial (markdown-mirror/<render-page-content test-repo @conn page {})
                  _ (is (= (markdown-mirror/render-page-content-full @conn page {}) initial))
                  report (d/transact! conn [{:db/id (:db/id edit-block)
                                             :block/title "block 3 edited"}])
                  _ (evict-tx! test-repo conn report)
                  full (<count-update-block-content-calls
                        #(markdown-mirror/render-page-content-full @conn page {}))
                  incremental (<count-update-block-content-calls
                               #(markdown-mirror/<render-page-content test-repo @conn page {}))]
            (is (= (:content full) (:content incremental)))
            (is (> (:calls full) block-count))
            (is (<= (:calls incremental) 8)
                "A single edit must not serialize the entire page again."))
          (p/catch #(is false (str %)))
          (p/finally done)))))

(deftest cold-render-edit-keeps-latest-content-test
  (async done
    (let [{:keys [platform files]} (fake-platform)
          opts {:platform platform}
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "Batch"}
                   :blocks (mapv #(hash-map :block/title (str "row " %)) (range 130))}]})
          page (db-test/find-page-by-title @conn "Batch")
          block (db-test/find-block-by-content @conn "row 100")
          _ (markdown-mirror/set-enabled! test-repo true)
          initial-report (d/transact! conn [{:db/id (:db/id block) :block/title "intermediate"}])]
      (-> (p/let [_ (markdown-mirror/<handle-tx-report! test-repo conn initial-report (assoc opts :defer? true))
                  race (let [pending (markdown-mirror/<flush-repo! test-repo opts)]
                         [pending (d/transact! conn [{:db/id (:db/id block) :block/title "revised"}])])
                  _ (markdown-mirror/<handle-tx-report! test-repo conn (second race) (assoc opts :defer? true))
                  _ (first race)
                  _ (markdown-mirror/<flush-repo! test-repo opts)]
            (is (= (markdown-mirror/render-page-content-full @conn page {})
                   (get @files (page-path "pages/Batch.md")))))
          (p/catch #(is false (str %)))
          (p/finally (fn [] (markdown-mirror/set-enabled! test-repo false) (done)))))))

(deftest transitive-embed-edit-matches-full-test
  (async done
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "Chain"}
                                     :blocks (mapv #(hash-map :block/title %) ["A" "B" "C" "D"])}]})
          page (db-test/find-page-by-title @conn "Chain")
          blocks (mapv #(db-test/find-block-by-content @conn %) ["A" "B" "C" "D"])]
      (doseq [[source target] (partition 2 1 blocks)]
        (d/transact! conn [{:db/id (:db/id source) :block/link (:db/id target)}]))
      (-> (p/let [_ (markdown-mirror/<render-page-content test-repo @conn page {})
                  _ (evict-tx! test-repo conn
                              (d/transact! conn [{:db/id (:db/id (last blocks)) :block/title "revised"}]))
                  content (markdown-mirror/<render-page-content test-repo @conn page {})]
            (is (= (markdown-mirror/render-page-content-full @conn page {}) content)))
          (p/catch #(is false (str %)))
          (p/finally done)))))

(deftest embed-source-properties-match-full-test
  (async done
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:user.property/priority {:logseq.property/type :number}}
                 :pages-and-blocks [{:page {:block/title "Properties"}
                                     :blocks [{:block/title "source"
                                               :build/properties {:user.property/priority 1}}
                                              {:block/title "target"}]}]})
          page (db-test/find-page-by-title @conn "Properties")
          source (db-test/find-block-by-content @conn "source")
          target (db-test/find-block-by-content @conn "target")]
      (d/transact! conn [{:db/id (:db/id source) :block/link (:db/id target)}])
      (-> (p/let [content (markdown-mirror/<render-page-content test-repo @conn page {})]
            (is (= (markdown-mirror/render-page-content-full @conn page {}) content)))
          (p/catch #(is false (str %)))
          (p/finally done)))))

(deftest source-child-embed-keeps-independent-context-test
  (async done
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "Source"}
                                     :blocks [{:block/title "outer"
                                               :build/children [{:block/title "child"}]}]}
                                    {:page {:block/title "Target"}
                                     :blocks [{:block/title "target"}]}]})
          page (db-test/find-page-by-title @conn "Source")
          target (db-test/find-block-by-content @conn "target")]
      (doseq [title ["outer" "child"]]
        (d/transact! conn [{:db/id (:db/id (db-test/find-block-by-content @conn title))
                           :block/link (:db/id target)}]))
      (-> (p/let [content (markdown-mirror/<render-page-content test-repo @conn page {})]
            (is (= (markdown-mirror/render-page-content-full @conn page {}) content)))
          (p/catch #(is false (str %)))
          (p/finally done)))))

(deftest superseded-rename-cleans-original-path-test
  (async done
    (let [{:keys [platform files]} (fake-platform)
          opts {:platform platform :defer? true}
          conn (db-test/create-conn-with-blocks
                [{:page {:block/title "Before"} :blocks [{:block/title "initial"}]}])
          page (db-test/find-page-by-title @conn "Before")
          block (db-test/find-block-by-content @conn "initial")]
      (markdown-mirror/set-enabled! test-repo true)
      (-> (p/let [_ (markdown-mirror/<mirror-page! test-repo @conn (:db/id page) opts)
                  rename-report (d/transact! conn [{:db/id (:db/id page)
                                                    :block/title "After" :block/name "after"}])
                  _ (markdown-mirror/<handle-tx-report! test-repo conn rename-report opts)
                  race (let [pending (markdown-mirror/<flush-repo! test-repo opts)]
                         [pending (d/transact! conn [{:db/id (:db/id block) :block/title "latest"}])])
                  _ (markdown-mirror/<handle-tx-report! test-repo conn (second race) opts)
                  _ (first race)
                  _ (markdown-mirror/<flush-repo! test-repo opts)]
            (is (= {(page-path "pages/After.md")
                    (markdown-mirror/render-page-content-full @conn page {})}
                   @files)))
          (p/catch #(is false (str %)))
          (p/finally (fn [] (markdown-mirror/set-enabled! test-repo false) (done)))))))

(deftest deep-outline-renders-without-recursion-test
  (async done
    (let [depth 1500
          conn (db-test/create-conn-with-blocks [{:page {:block/title "Deep"}}])
          page (db-test/find-page-by-title @conn "Deep")]
      (d/transact! conn
                   (mapv (fn [i]
                           {:db/id (- (inc i))
                            :block/uuid (random-uuid)
                            :block/title "node"
                            :block/page (:db/id page)
                            :block/parent (if (zero? i) (:db/id page) (- i))
                            :block/order "a0"})
                         (range depth)))
      (-> (p/let [content (markdown-mirror/<render-page-content test-repo @conn page {})]
            (is (= (str (page-marker (:block/uuid page)) "\n\n"
                        (string/join "\n" (map #(str (.repeat "  " %) "- node") (range depth))))
                   content)))
          (p/catch #(is false (str %)))
          (p/finally done)))))
