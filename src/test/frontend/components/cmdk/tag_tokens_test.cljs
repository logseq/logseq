(ns frontend.components.cmdk.tag-tokens-test
  (:require [cljs.test :refer [deftest is testing]]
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
    (is (= "#Lecture" (tag-tokens/search-text "#Lecture")))))

(deftest token-at-caret
  (let [tokens (tag-tokens/parse "ab #lec cd")]
    (is (nil? (tag-tokens/token-at-caret tokens 3)) "before the # is outside")
    (is (= "lec" (:name (tag-tokens/token-at-caret tokens 4))))
    (is (= "lec" (:name (tag-tokens/token-at-caret tokens 7))) "right at the end is inside")
    (is (nil? (tag-tokens/token-at-caret tokens 8)))))

(deftest replace-token
  (let [s "ab #lec cd"
        token (first (tag-tokens/parse s))]
    (is (= ["ab #Lecture cd" 11] (tag-tokens/replace-token s token "Lecture")))
    (is (= ["ab #[[Fall 2026]] cd" 17] (tag-tokens/replace-token s token "Fall 2026")))))

(def ^:private tags
  [{:block/title "lecture-notes" :page-count 3}
   {:block/title "Lectures" :page-count 1}
   {:block/title "Lecture" :page-count 40}
   {:block/title "Electures" :page-count 99}
   {:block/title "Book" :page-count 7}])

(deftest rank-tiers
  (testing "exact, then prefix, then contains; shorter titles first within a tier"
    (is (= ["Lecture" "Lectures" "lecture-notes" "Electures"]
           (map :block/title (tag-tokens/rank "lecture" tags))))
    (is (= ["Lecture" "Lectures" "lecture-notes" "Electures"]
           (map :block/title (tag-tokens/rank "LEC" tags))))
    (is (= [0 1 1 2] (map :match (tag-tokens/rank "lecture" tags)))))
  (testing "a blank query lists every tag, most used first"
    (is (= ["Electures" "Lecture" "Book" "lecture-notes" "Lectures"]
           (map :block/title (tag-tokens/rank "" tags))))))

(deftest ghost-suffix
  (is (= "ture" (tag-tokens/ghost-suffix "lec" {:block/title "Lecture"})))
  (is (nil? (tag-tokens/ghost-suffix "Lecture" {:block/title "Lecture"})))
  (is (nil? (tag-tokens/ghost-suffix "ect" {:block/title "Lecture"})))
  (is (nil? (tag-tokens/ghost-suffix "" {:block/title "Lecture"}))))

(deftest did-you-mean
  (testing "a swapped or extra letter suggests the tag"
    (is (= "Lecture" (:block/title (tag-tokens/did-you-mean "Lectrue" tags))))
    (is (= "Book" (:block/title (tag-tokens/did-you-mean "Bok" tags)))))
  (testing "nothing when a tag already starts with what was typed"
    (is (nil? (tag-tokens/did-you-mean "Lect" tags))))
  (testing "nothing for unrelated or very short names"
    (is (nil? (tag-tokens/did-you-mean "Groceries" tags)))
    (is (nil? (tag-tokens/did-you-mean "Bo" tags)))))
