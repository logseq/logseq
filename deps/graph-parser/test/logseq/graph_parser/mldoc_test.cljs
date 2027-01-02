(ns logseq.graph-parser.mldoc-test
  (:require [logseq.test-text :as u :refer [sample]]
            [cljs.test :refer [testing deftest are is]]
            [logseq.graph-parser.mldoc :as gp-mldoc]
            [logseq.graph-parser.text :as text]))

(def md-config (gp-mldoc/default-config :markdown))

(deftest src-test
  (is (= [["Src"
           {:lines [u/han-grin-nfd "\n"]
            :pos_meta {:start_pos 4 :end_pos 15}
            :full_content (str "```\n" u/han-grin-nfd "\n```")}]
          {:start_pos 0 :end_pos 18}]
         (first (gp-mldoc/->edn (str "```\n" u/han-grin-nfd "\n```") md-config))))
  (is (= [["Src"
           {:lines [": hello" "\n"],
            :pos_meta {:start_pos 4, :end_pos 12},
            :full_content "```\n: hello\n```"}]
          {:start_pos 0, :end_pos 15}]
         (first (gp-mldoc/->edn "```
: hello
```" md-config)))
      "Basic src example")

  (is (= [["Src"
           {:lines ["  hello" "\n" "  world" "\n"],
            :pos_meta {:start_pos 7, :end_pos 25},
            :full_content "```\nhello\nworld\n```"}]
          {:start_pos 1, :end_pos 29}]
         (second (gp-mldoc/->edn "
  ```
  hello
  world
  ```
" md-config)))
      "Src example with leading whitespace"))

(defn- get-properties
  [x]
  (->> (gp-mldoc/->edn x md-config)
       ffirst second
       (map (fn [[k v ast]]
              [(keyword k) (text/parse-property k v ast {})]))
       (into {})))

(deftest md-properties-test
  (are [x y] (= y (get-properties x))

    (str "property:: [[" u/page-label "]], [[" u/hebrew "]]")
    {:property #{u/page-label u/hebrew}}

    ;; reference values
    "property:: [[foo]], [[bar]]"
    {:property #{"foo" "bar"}}

    ;; comma separated
    "tags:: foo, bar, foo"
    {:tags #{"foo" "bar"}}))

(deftest name-definition-test
  (is (= [["List"
           [{:content [["Paragraph" [["Plain" (sample "definition")]]]],
             :items [],
             :name [["Plain" "term"]],
             :indent 0,
             :ordered false}]]
          {:start_pos 0, :end_pos (+ 7 (js/Buffer.byteLength (sample "definition")))}]
         (first (gp-mldoc/->edn (str "term\n: " (sample "definition")) md-config)))))

(deftest macro-with-script-markup-test
  (testing "inline macros can contain superscript and subscript markup"
    (are [content ast] (= ast (gp-mldoc/inline->edn content md-config))
      (str "{{cloze " (sample "Ca^{ +2} ions}}"))
      [["Macro" {:name "cloze" :arguments [(sample "Ca^{ +2} ions")]}]]

      "{{cloze H_{2}O}}"
      [["Macro" {:name "cloze" :arguments ["H_{2}O"]}]]

      "{{cloze Ca^{+2}}}"
      [["Macro" {:name "cloze" :arguments ["Ca^{+2}"]}]]

      (str "{{foo " (sample "Ca^{ +2} ions, [[a, b]], \"c, d\"}}"))
      [["Macro" {:name "foo" :arguments [(sample "Ca^{ +2} ions") "[[a, b]]" "\"c, d\""]}]]

      ;; Nested page references retain their brackets during macro recovery.
      "{{cloze Ca^{ +2} [[outer [[inner]]]]}}"
      [["Macro" {:name "cloze" :arguments ["Ca^{ +2} [[outer [[inner]]]]"]}]]))

  (testing "normal macros without script markup are not modified"
    (are [content ast] (= ast (gp-mldoc/inline->edn content md-config))
      (str "{{cloze " (sample "simple text}}"))
      [["Macro" {:name "cloze" :arguments [(sample "simple text")]}]]

      "{{foo a, b, c}}"
      [["Macro" {:name "foo" :arguments ["a" "b" "c"]}]]

      (str "{{cloze [[" (sample "page name]]}}"))
      [["Macro" {:name "cloze" :arguments [(str "[[" (sample "page name]]"))]}]]))

  (testing "block parsing keeps the issue reproduction as macro nodes"
    (is (= [["Plain" "This is usually highlighted by the accumulation of the "]
            ["Macro" {:name "cloze" :arguments [(sample "Ca^{ +2} ions")]}]
            ["Plain" " . This will be seen as "]
            ["Macro" {:name "cloze" :arguments ["<ins>large flocculent amorphous densities in TEM</ins>"]}]]
           (-> (gp-mldoc/->edn
                (str "- This is usually highlighted by the accumulation of the {{cloze " (sample "Ca^{ +2} ions}} . This will be seen as {{cloze <ins>large flocculent amorphous densities in TEM</ins>}}"))
                md-config)
               ffirst
               second
               :title)))

    (is (= [["Plain" (sample "Water formula is ")]
            ["Macro" {:name "cloze" :arguments ["H_{2}O"]}]]
           (-> (gp-mldoc/->edn
                (str "- " (sample "Water formula is {{cloze H_{2}O}}"))
                md-config)
               ffirst
               second
               :title)))))

(defn- parse-properties
  [text]
  (->> (gp-mldoc/->edn text (gp-mldoc/default-config :org))
       (filter #(= "Properties" (ffirst %)))
       ffirst
       second))

(deftest org-properties-test
  (testing "just title"
    (let [content (str "#+TITLE:   " (sample "some title   "))
          props (parse-properties content)]
      (is (= (sample "some title   ") (second (first props))))))

  (testing "filetags"
    (let [content "#+FILETAGS:   :tag1:tag2:@tag:
#+TAGS: tag3
body"
          props (parse-properties content)]
      (is ["@tag" "tag1" "tag2"] (sort (:filetags props)))
      (is ["@tag" "tag1" "tag2" "tag3"] (sort (:tags props))))))

(deftest remove-indentation-spaces
  (testing "Remove indentations for every line"
    (is (=  (sample "block 1.1\n  line 1\n    line 2\nline 3\nline 4")
            (let [s (sample "block 1.1
    line 1
      line 2
 line 3
line 4")]
              (gp-mldoc/remove-indentation-spaces s 2 false))))
    (is (=  (str "\t- " (sample "block 1.1\n  line 1\n    line 2\nline 3\nline 4"))
            (let [s (str "\t- " (sample "block 1.1
\t    line 1
\t      line 2
\t line 3
\tline 4"))]
              (gp-mldoc/remove-indentation-spaces s 3 false))))))
