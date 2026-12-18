(ns frontend.components.cmdk.list-item-test
  (:require [cljs.test :refer [deftest is testing]]
            [frontend.components.cmdk.list-item :as list-item]))

(deftest current-page-badge-placement-test
  (testing "page result in current page gets text badge"
    (is (= {:text-badge "Current Page"}
           (list-item/current-page-badge-placement
            {:current-page? true
             :result-type :page}))))
  (testing "block result in current page gets header badge"
    (is (= {:header-badge "Current Page"}
           (list-item/current-page-badge-placement
            {:current-page? true
             :result-type :block}))))
  (testing "non current-page results do not get badge"
    (is (nil? (list-item/current-page-badge-placement
               {:current-page? false
                :result-type :page})))
    (is (nil? (list-item/current-page-badge-placement
               {:current-page? false
                :result-type :block})))
    (is (nil? (list-item/current-page-badge-placement
               {:current-page? true
                :result-type :unknown})))))

(deftest current-page-badge-node-test
  (testing "badge node renders expected class and label"
    (is (= [:span.cp__cmdk-current-page-badge "Current Page"]
           (list-item/current-page-badge-node "Current Page"))))
  (testing "blank labels do not render badge node"
    (is (nil? (list-item/current-page-badge-node "")))
    (is (nil? (list-item/current-page-badge-node nil)))))

(def ^:private hl-attrs {:class "ui__list-item-highlighted-span"})

(defn- style-wikilinks
  [hiccup]
  (#'list-item/style-wikilinks hiccup))

(defn- highlight
  "Block/property text as rendered by `highlight-query*`."
  [query text]
  (list-item/highlight-query* {} query text))

(defn- page-result
  "Page result text as built by `cmdk.core/page-item`: the FTS highlight
   hiccup nested inside a data-testid span."
  [title before hl after]
  [:span {"data-testid" title}
   [:span (list [:span before]
                [:span hl-attrs hl]
                [:span after])]])

(defn- page-reference
  [page]
  [:span.page-reference
   [:span.bracket "[["]
   [:span.page-ref page]
   [:span.bracket "]]"]])

(deftest style-wikilinks-real-ref-test
  (testing "a real page ref is styled and the highlighted query keeps its attrs"
    (is (= [:span {"data-testid" "see [[Page]]"}
            [:span hl-attrs "see"]
            [:span " "]
            (page-reference "Page")]
           (style-wikilinks (highlight "see" "see [[Page]]"))))))

(deftest style-wikilinks-empty-and-malformed-refs-test
  (testing "empty, blank and malformed refs render as plain text"
    (doseq [text ["zebra [[]] ref"
                  "zebra [[ ]] ref"
                  "zebra [[]]] ref"
                  "zebra [[[[]]]] ref"
                  "zebra [[[]]] ref"]]
      (let [hiccup (highlight "zebra" text)]
        (is (= hiccup (style-wikilinks hiccup)) text)))))

(deftest style-wikilinks-mixed-refs-test
  (testing "an empty ref next to a real ref only styles the real one"
    (is (= [:span {"data-testid" "zebra [[]] and [[Foo]]"}
            [:span hl-attrs "zebra"]
            [:span " [[]] and "]
            (page-reference "Foo")]
           (style-wikilinks (highlight "zebra" "zebra [[]] and [[Foo]]"))))))

(deftest style-wikilinks-page-result-test
  (testing "page result with an empty ref doesn't throw and stays plain"
    (let [hiccup (page-result "zebra [[]] page" "" "zebra" " [[]] page")]
      (is (= hiccup (style-wikilinks hiccup)))))
  (testing "page result with a real ref styles the nested text"
    (is (= [:span {"data-testid" "zebra [[]] [[Foo]]"}
            [:span hl-attrs "zebra"]
            [:span " [[]] "]
            (page-reference "Foo")]
           (style-wikilinks
            (page-result "zebra [[]] [[Foo]]" "" "zebra" " [[]] [[Foo]]")))))
  (testing "a ref split by the query highlight keeps the highlight inside page-ref"
    (is (= [:span {"data-testid" "[[Zebra Page]]"}
            [:span.page-reference
             [:span.bracket "[["]
             [:span.page-ref hl-attrs "Zebra"]
             [:span.page-ref " Page"]
             [:span.bracket "]]"]]]
           (style-wikilinks (page-result "[[Zebra Page]]" "[[" "Zebra" " Page]]"))))))

(deftest option-name-test
  (testing "rows without a label-text are named by their text (no aria-label)"
    (is (nil? (list-item/option-name {:text "Lecture"})))
    (is (nil? (list-item/option-name {:text "Did you mean" :meta-info "3 pages"}))))
  (testing "a create row reads as drawn, its new name unquoted"
    (is (= "New page: newly"
           (list-item/option-name {:label-text "New page: newly"
                                   :text [:span [:span "New page:"] " " [:span "“newly”"]]}))))
  (testing "its tags, details and metadata follow as drawn"
    (is (= "Open page: Copy943 #Copyproject"
           (list-item/option-name {:label-text "Open page: Copy943" :text-tags "#Copyproject"})))
    (is (= "New page: Copy942 — also creates tag #Copytag942"
           (list-item/option-name {:label-text "New page: Copy942"
                                   :info "also creates tag #Copytag942"})))
    (is (= "Add #Lecture to this page · 3 pages"
           (list-item/option-name {:label-text "Add #Lecture to this page" :meta-info "3 pages"}))))
  (testing "rich details read as their text"
    (is (= "New page: Notes #Journal — Can't set built-in tags: \"Journal\""
           (list-item/option-name {:label-text "New page: Notes"
                                   :text-tags "#Journal"
                                   :info [:<> "Can't set built-in tags: " [:<> "\"Journal\""]]})))
    (is (= "New tag: a — 2 b"
           (list-item/option-name {:label-text "New tag: a"
                                   :info [:span {:class "x"} 2 " " (list [:span "b"])]})))))
