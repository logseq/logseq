(ns frontend.components.cmdk.tag-tokens-test
  (:require [cljs.test :refer [deftest is testing]]
            [clojure.string :as string]
            [frontend.components.cmdk.tag-tokens :as tag-tokens]))

(defn- names [s] (mapv :name (tag-tokens/parse s)))

(deftest parse-finds-tags-after-whitespace-only
  (testing "a # that opens the input or follows whitespace starts a tag"
    (is (= ["Lecture"] (names "Badabing Badaboom #Lecture")))
    (is (= ["Lecture"] (names "#Lecture")))
    (is (= ["a" "b"] (names "Title #a #b")))
    (is (= ["a"] (names "Title\t#a"))))
  (testing "C#, URLs and other mid-word #s stay text"
    (is (= [] (names "C#")))
    (is (= [] (names "Learning C# basics")))
    (is (= [] (names "https://example.com/page#section")))
    (is (= [] (names "example.com/#/route")))
    (is (= ["tag"] (names "https://example.com/#a #tag"))))
  (testing "## and names with # in them aren't tags"
    (is (= [] (names "## Heading")))
    (is (= [] (names "#C#")))
    (is (= [] (names "#[[x #y]]")))
    (is (= ["z"] (names "#[[x #y]] #z")))))

(deftest parse-positions
  (is (= [{:start 6 :end 14 :name "Lecture" :bracket? false :closed? true}]
         (tag-tokens/parse "Title #Lecture")))
  (testing "a comma ends a plain tag"
    (is (= [{:start 0 :end 2 :name "a" :bracket? false :closed? true}
            {:start 4 :end 6 :name "b" :bracket? false :closed? true}]
           (tag-tokens/parse "#a, #b"))))
  (testing "tags end where the editor's parser ends them"
    (is (= ["Lecture"] (names "Notes #Lecture.")))
    (is (= ["Lecture" "Lecture" "Lecture"] (names "#Lecture! #Lecture? #Lecture:")))
    (is (= ["Lecture"] (names "a #Lecture's notes")))
    (is (= ["Foo" "Foo"] (names "#Foo.. #Foo;")))
    (is (= {:start 6 :end 14} (select-keys (first (tag-tokens/parse "Notes #Lecture.")) [:start :end]))))
  (testing "a . or ; inside a tag stays part of it"
    (is (= ["v1.2"] (names "#v1.2 notes")))
    (is (= ["a.b"] (names "#a.b.")))
    (is (= ["Foo;bar"] (names "#Foo;bar"))))
  (testing "a # with only punctuation after it isn't a tag"
    (is (= [] (names "#. more")))))

(deftest parse-bracket-tags
  (testing "#[[...]] holds a name with spaces"
    (is (= [{:start 6 :end 20 :name "Fall 2026" :bracket? true :closed? true}]
           (tag-tokens/parse "Notes #[[Fall 2026]]")))
    (is (= ["Fall 2026" "x"] (names "#[[Fall 2026]] #x"))))
  (testing "an unclosed #[[ runs to the end while it's being typed"
    (is (= [{:start 0 :end 10 :name "Fall 20" :bracket? true :closed? false}]
           (tag-tokens/parse "#[[Fall 20")))))

(deftest parse-lone-hash
  (testing "a lone trailing # is a token with a blank name (just typed #)"
    (is (= [{:start 6 :end 7 :name "" :bracket? false :closed? true}]
           (tag-tokens/parse "Title #")))
    (is (= [""] (names "#"))))
  (testing "a lone # followed by more text is text"
    (is (= [] (names "a # b")))
    (is (= ["b"] (names "a # #b")))))

(deftest tag-names-and-title
  (is (= ["Lecture"] (tag-tokens/tag-names "Badabing Badaboom #Lecture")))
  (is (= "Badabing Badaboom" (tag-tokens/strip-tags "Badabing Badaboom #Lecture")))
  (is (= "Badabing Badaboom" (tag-tokens/strip-tags "Badabing #Lecture Badaboom")))
  (is (= ["Fall 2026" "Lecture"] (tag-tokens/tag-names "Notes #[[Fall 2026]] #Lecture #Lecture")))
  (testing "duplicates differing only in case count once, first spelling wins"
    (is (= ["zork"] (tag-tokens/tag-names "DupZ #zork #Zork"))))
  (is (= "Notes" (tag-tokens/strip-tags "Notes #[[Fall 2026]] #Lecture")))
  (testing "a lone # isn't a tag, and isn't kept in the title either"
    (is (= [] (tag-tokens/tag-names "Title #")))
    (is (= "Title" (tag-tokens/strip-tags "Title #"))))
  (testing "a # that isn't a tag token stays in the title"
    (is (= "Meeting # 3" (tag-tokens/strip-tags "Meeting # 3")))
    (is (= "Notes #a#b" (tag-tokens/strip-tags "Notes #a#b #Book"))))
  (testing "C# stays in the title"
    (is (= "C# tips" (tag-tokens/strip-tags "C# tips #Lecture"))))
  (testing "punctuation after a tag closes up; separators between tags go"
    (is (= "Notes." (tag-tokens/strip-tags "Notes #Lecture.")))
    (is (= "Notes" (tag-tokens/strip-tags "Notes #Lecture, #Book")))
    (is (= "Meeting about x" (tag-tokens/strip-tags "Meeting #a, #b about x")))
    (is (= "Notes" (tag-tokens/strip-tags "#Lecture, Notes")))
    (is (= "Notes, more" (tag-tokens/strip-tags "Notes #Lecture, more")))))

(deftest search-text
  (is (= "Badabing Badaboom" (tag-tokens/search-text "Badabing Badaboom #Lecture")))
  (is (= "Badabing Badaboom" (tag-tokens/search-text "Badabing Badaboom #")))
  (is (= "Notes" (tag-tokens/search-text "Notes #[[Fall 2026]]")))
  (is (= "C# tips" (tag-tokens/search-text "C# tips")))
  (testing "a bare tag still searches for itself"
    (is (= "#Lecture" (tag-tokens/search-text "#Lecture"))))
  (testing "a lone # names no tag and searches nothing, as the empty input"
    (is (= "" (tag-tokens/search-text "#")))
    (is (= "" (tag-tokens/search-text "  #")))
    (is (= "" (tag-tokens/search-text "#[[")))))

(deftest token-at-caret
  (let [tokens (tag-tokens/parse "ab #lec cd")]
    (is (nil? (tag-tokens/token-at-caret tokens 3)) "before the # is outside")
    (is (= "lec" (:name (tag-tokens/token-at-caret tokens 4))))
    (is (= "lec" (:name (tag-tokens/token-at-caret tokens 7))) "right at the end is inside")
    (is (nil? (tag-tokens/token-at-caret tokens 8))))
  (testing "given the text, a caret past `.`s a tag can't end with is still in it"
    (let [s "ab #Node. cd"
          tokens (tag-tokens/parse s)]
      (is (= {:name "Node" :reach 9} (select-keys (tag-tokens/token-at-caret tokens 9 s) [:name :reach])))
      (is (nil? (tag-tokens/token-at-caret tokens 9)) "not without it")
      (is (nil? (tag-tokens/token-at-caret tokens 10 s)) "a space ends it"))))

(deftest sole-tag
  (is (= "Lecture" (tag-tokens/sole-tag "#Lecture")))
  (is (= "Fall 2026" (tag-tokens/sole-tag " #[[Fall 2026]] ")))
  (is (nil? (tag-tokens/sole-tag "Notes #Lecture")))
  (is (nil? (tag-tokens/sole-tag "#a #b")))
  (is (nil? (tag-tokens/sole-tag "#")) "a lone # names no tag")
  (is (nil? (tag-tokens/sole-tag "#C#")) "C# isn't a tag")
  (is (= "Lecture" (tag-tokens/sole-tag "#Lecture #")) "a lone # just typed doesn't count"))

(deftest tag-text-round-trips
  (testing "a name is written plain only when it reads back as itself"
    (is (= "#Lecture" (tag-tokens/->text "Lecture")))
    (is (= "#v1.2" (tag-tokens/->text "v1.2")))
    (is (= "#C++" (tag-tokens/->text "C++"))))
  (testing "otherwise in brackets"
    (doseq [n ["Fall 2026" "a,b" "Children's" "What?" "Wow!" "C++:notes" "say \"hi\"" "v1." "end;"]]
      (is (= (str "#[[" n "]]") (tag-tokens/->text n)) n)))
  (testing "whatever the name, the text names that tag again"
    (doseq [n ["Lecture" "Fall 2026" "Children's" "What?" "v1." "a.b" "x;y" "Books [to read]" "a b]"]]
      (let [[token & more] (tag-tokens/parse (str "Notes " (tag-tokens/->text n)))]
        (is (= n (:name token)) n)
        (is (empty? more) n))))
  (testing "a name neither form reads back as can't be written"
    (is (nil? (tag-tokens/->text "a b]]c")))
    (is (nil? (tag-tokens/->text "C#")))))

(deftest replace-token
  (let [s "ab #lec cd"
        token (first (tag-tokens/parse s))]
    (is (= ["ab #Lecture cd" 11] (tag-tokens/replace-token s token "Lecture")))
    (is (= ["ab #[[Fall 2026]] cd" 17] (tag-tokens/replace-token s token "Fall 2026"))))
  (testing "picking adds a space after the tag, so typing goes on outside it"
    (let [s "Notes #lec"
          token (first (tag-tokens/parse s))]
      (is (= ["Notes #Lecture " 15] (tag-tokens/replace-token s token "Lecture" :space? true))))
    (testing "and steps over one that's already there"
      (let [s "Notes #lec more"
            token (first (tag-tokens/parse s))]
        (is (= ["Notes #Lecture more" 15] (tag-tokens/replace-token s token "Lecture" :space? true)))))
    (testing "an unclosed #[[ is closed"
      (let [s "Notes #[[Fall 20"
            token (first (tag-tokens/parse s))]
        (is (= ["Notes #[[Fall 2026]] " 21] (tag-tokens/replace-token s token "Fall 2026" :space? true)))))
    (testing "but not before punctuation that ends the tag"
      (let [s "Notes #lec, more"
            token (first (tag-tokens/parse s))]
        (is (= ["Notes #Lecture, more" 14] (tag-tokens/replace-token s token "Lecture" :space? true))))
      (let [s "Notes #lec."
            token (first (tag-tokens/parse s))]
        (is (= ["Notes #Lecture." 14] (tag-tokens/replace-token s token "Lecture" :space? true))))))
  (testing "a tag that would run into the text after it is bracketed"
    (let [s "Notes #[[Lectrue]]s"
          token (first (tag-tokens/parse s))]
      (is (= ["Notes #[[Lecture]]s" 18] (tag-tokens/replace-token s token "Lecture"))))))

(def ^:private tags
  (tag-tokens/index-tags
   [{:block/title "lecture-notes" :page-count 3}
    {:block/title "Lectures" :page-count 1}
    {:block/title "Lecture" :page-count 40}
    {:block/title "Electures" :page-count 99}
    {:block/title "Book" :page-count 7}]))

(deftest rank-tiers
  (testing "exact, then prefix, then contains; shorter titles first within a tier"
    (is (= ["Lecture" "Lectures" "lecture-notes" "Electures"]
           (map :block/title (tag-tokens/rank "lecture" tags))))
    (is (= ["Lecture" "Lectures" "lecture-notes" "Electures"]
           (map :block/title (tag-tokens/rank "LEC" tags))))
    (is (= [0 1 1 2] (map :match (tag-tokens/rank "lecture" tags)))))
  (testing "ties go to the tag on more pages"
    (is (= ["Lecturf" "Lecturg"]
           (map :block/title (tag-tokens/rank "lec" (tag-tokens/index-tags
                                                     [{:block/title "Lecturg" :page-count 1}
                                                      {:block/title "Lecturf" :page-count 5}]))))))
  (testing "a blank query ranks nothing (the picker asks for a tag)"
    (is (empty? (tag-tokens/rank "" tags)))))

(deftest ghost-suffix
  (is (= "ture" (tag-tokens/ghost-suffix "lec" "Lecture")))
  (is (nil? (tag-tokens/ghost-suffix "Lecture" "Lecture")))
  (is (nil? (tag-tokens/ghost-suffix "ect" "Lecture")))
  (is (nil? (tag-tokens/ghost-suffix "" "Lecture")))
  (testing "it shows what ⇥ writes: a name that needs brackets completes only inside them"
    (is (nil? (tag-tokens/ghost-suffix "fall" "Fall 2026")))
    (is (= " 2026]]" (tag-tokens/ghost-suffix "[[fall" "Fall 2026")))
    (is (= "]]" (tag-tokens/ghost-suffix "[[Fall 2026" "Fall 2026")))))

(deftest did-you-mean
  (testing "a swapped or extra letter suggests the tag"
    (is (= "Lecture" (:block/title (tag-tokens/did-you-mean "Lectrue" tags))))
    (is (= "Book" (:block/title (tag-tokens/did-you-mean "Bok" tags)))))
  (testing "nothing when a tag already starts with what was typed"
    (is (nil? (tag-tokens/did-you-mean "Lect" tags))))
  (testing "nothing for unrelated or very short names"
    (is (nil? (tag-tokens/did-you-mean "Groceries" tags)))
    (is (nil? (tag-tokens/did-you-mean "Bo" tags))))
  (testing "of two as close, the tag on more pages"
    (is (= "Bark" (:block/title (tag-tokens/did-you-mean "Bak" (tag-tokens/index-tags
                                                                [{:block/title "Bank" :page-count 1}
                                                                 {:block/title "Bark" :page-count 9}])))))))

(defn- typed
  "`s` with the caret at `caret` after the bracket edit for the input event,
   as [value caret], or nil for a plain edit."
  [s caret input-type data]
  (when-let [{splice :replace caret' :caret} (tag-tokens/bracket-edit s caret input-type data)]
    [(if-let [[from to text] splice] (str (subs s 0 from) text (subs s to)) s) caret']))

(deftest bracket-edit
  (testing "the [ that makes #[[ closes it, the caret between the brackets"
    (is (= ["#[[]]" 3] (typed "#[" 2 "insertText" "[")))
    (is (= ["Notes #[[]]" 9] (typed "Notes #[" 8 "insertText" "[")))
    (is (= ["Notes #[[]] more" 9] (typed "Notes #[ more" 8 "insertText" "["))))
  (testing "but not before text, nor where # starts no tag"
    (is (nil? (typed "#[hello" 2 "insertText" "[")))
    (is (nil? (typed "C#[" 3 "insertText" "[")))
    (is (nil? (typed "#" 1 "insertText" "[")) "the first [ is plain"))
  (testing "] steps over a closing ]"
    (is (= ["#[[hello]]" 9] (typed "#[[hello]]" 8 "insertText" "]")))
    (is (= ["#[[hello]]" 10] (typed "#[[hello]]" 9 "insertText" "]")))
    (is (nil? (typed "#[[hello]]" 10 "insertText" "]")) "past the tag it's typed")
    (is (nil? (typed "#[[hello" 8 "insertText" "]")) "an open tag closes as typed"))
  (testing "⌫ in an empty #[[]] takes back the [ that closed it"
    (is (= ["#[" 2] (typed "#[[]]" 3 "deleteContentBackward" nil)))
    (is (= ["Notes #[ more" 8] (typed "Notes #[[]] more" 9 "deleteContentBackward" nil)))
    (is (nil? (typed "#[[a]]" 4 "deleteContentBackward" nil)) "a name is deleted as typed")
    (is (nil? (typed "#[[]]" 5 "deleteContentBackward" nil)))))

(deftest create-tag-row-name
  ;; what the Create tag row names: the sole tag, else the text after the #
  (let [tag-name #(string/trim (or (tag-tokens/sole-tag %) (tag-tokens/class-text %)))]
    (testing "text typed inside #[[ ]] is the tag's name"
      (is (= "hello" (tag-name "#[[hello]]"))))
    (testing "an empty #[[]] names nothing, as a lone # doesn't"
      (is (= "" (tag-name "#[[]]")))
      (is (= "" (tag-name "#[[")))
      (is (= "" (tag-name "#"))))
    (testing "text after an empty #[[]] is the name, never \"[[]] hello\""
      (is (= "hello" (tag-name "#[[]] hello"))))
    (testing "no tag token: what follows the #s, as before"
      (is (= "Research" (tag-name "# Research")))
      (is (= "Research" (tag-name "##Research"))))))
