(ns logseq.e2e.import-basic-test
  (:require
   [clojure.string :as string]
   [clojure.test :refer [deftest is testing use-fixtures]]
   [logseq.e2e.api :refer [ls-api-call!]]
   [logseq.e2e.assert :as assert]
   [logseq.e2e.fixtures :as fixtures]
   [logseq.e2e.graph :as graph]
   [logseq.e2e.locator :as loc]
   [logseq.e2e.util :as util]
   [wally.main :as w])
  (:import
   (java.nio.file Paths)))

(use-fixtures :once fixtures/open-page)
(use-fixtures :each fixtures/new-logseq-page fixtures/validate-graph)

(defn- open-import!
  []
  (util/double-esc)
  (w/click ".toolbar-dots-btn")
  (w/click (loc/filter "[role='menuitem']" :has-text "Import"))
  (w/wait-for ".importer"))

(deftest import-options-and-invalid-edn-preserve-current-graph-test
  (testing "browser import exposes supported sources and rejects invalid EDN atomically"
    (let [current-graph (ls-api-call! :app.getCurrentGraph)
          invalid-file (Paths/get "resources/invalid-db-export.edn"
                                  (into-array String []))
          graph-name (str "invalid-import-" (random-uuid))]
      (open-import!)
      (doseq [selector ["#import-sqlite-db"
                        "#import-sqlite-zip"
                        "#import-file-graph"
                        "#import-debug-transit"
                        "#import-db-edn"]]
        (assert/assert-have-count selector 1))
      (.setInputFiles (w/-query "#import-db-edn") invalid-file)
      (w/wait-for "#modal-headline")
      (w/click (loc/filter "button" :has-text "Submit"))
      (assert/assert-is-visible ".ui__toast")
      (assert/assert-is-visible "#modal-headline")
      (w/fill ".form-input" graph-name)
      (w/click (loc/filter "button" :has-text "Submit"))
      (w/wait-for ".ui__toast")
      (assert/assert-is-hidden ".ui__loading, .loading-graph")
      (is (= current-graph (ls-api-call! :app.getCurrentGraph)))
      (graph/goto-all-graphs)
      (assert/assert-is-hidden
       (loc/filter "#main-content-container" :has-text graph-name)))))

(def ^:private og-favorites-graph-dir
  (.toAbsolutePath (Paths/get "resources/og-favorites-graph" (into-array String []))))

(def ^:private expected-imported-favorites
  ["Alpha" "Projects" "bar" "Instant Nudeln" "Dec 10th, 2026"])

(defn- open-left-sidebar!
  []
  (when-not (w/visible? "#left-sidebar.is-open")
    (w/click "#left-menu")
    (w/wait-for "#left-sidebar.is-open")))

(defn- favorite-item-texts
  []
  (->> (w/all-text-contents ".favorites .favorite-item")
       (map string/trim)
       (remove string/blank?)
       vec))

(defn- wait-for-import-finished!
  []
  (w/wait-for (loc/filter ".ui__toast" :has-text "Import finished") {:timeout 60000})
  (assert/assert-is-hidden ".ui__loading, .loading-graph")
  (when (w/visible? "#modal-headline")
    (let [close-btn (loc/filter "button" :has-text "Close")]
      (when (w/visible? close-btn)
        (w/click close-btn))))
  (assert/assert-graph-loaded?))

(defn- import-og-favorites-graph!
  [graph-name]
  (open-import!)
  (.setInputFiles (w/-query "#import-file-graph") og-favorites-graph-dir)
  ;; import-file-graph on-change is debounced 1000ms
  (util/wait-timeout 1500)
  (w/wait-for (loc/filter "label" :has-text "Graph name") {:timeout 15000})
  (w/fill "input[placeholder=\"Graph name\"]" graph-name)
  (w/click (loc/filter "button" :has-text "Submit"))
  (w/wait-for (loc/filter "#modal-headline" :has-text "Import preview") {:timeout 60000})
  (w/click (loc/filter "button" :has-text "Import"))
  (wait-for-import-finished!))

(deftest imported-og-favorites-appear-in-sidebar-without-reload-test
  (testing "File to DB graph import shows OG favorites in the sidebar immediately (db-test #1619)"
    (let [graph-name (str "og-favorites-" (random-uuid))]
      (import-og-favorites-graph! graph-name)
      (open-left-sidebar!)
      (assert/assert-is-visible (loc/filter ".favorites .favorite-item" :has-text "Alpha"))
      (let [before-reload (favorite-item-texts)]
        (is (= (set expected-imported-favorites) (set before-reload))
            (str "Favorites must appear without a reload, got: " (pr-str before-reload)))
        (is (= (count expected-imported-favorites) (count before-reload))))
      (util/refresh-until-graph-loaded)
      (open-left-sidebar!)
      (assert/assert-is-visible (loc/filter ".favorites .favorite-item" :has-text "Alpha"))
      (is (= (set expected-imported-favorites)
             (set (favorite-item-texts)))
          "Favorites remain after reload"))))
