(ns frontend.components.cmdk.tag-pill-test
  (:require [cljs.test :refer [deftest is testing use-fixtures]]
            [datascript.core :as d]
            [frontend.components.cmdk.tag-pill :as tag-pill]
            [frontend.components.cmdk.tag-tokens :as tag-tokens]
            [frontend.db :as db]
            [frontend.db.async :as db-async]
            [frontend.test.helper :as test-helper]
            [logseq.db :as ldb]
            [logseq.outliner.page :as outliner-page]
            [promesa.core :as p]))

(use-fixtures :each test-helper/start-and-destroy-db)

(defn- load-graph!
  []
  (test-helper/load-test-files
   {:classes {:Reading {} :Book {}}
    :pages-and-blocks [{:page {:block/title "Essay"}}
                       {:page {:block/title "Bk"}}
                       {:page {:block/title "Ns/Child"}}]})
  ;; Bk is an alias of the tag Book
  (let [conn (db/get-db test-helper/test-db false)]
    (d/transact! conn [[:db/add (:db/id (db/get-case-page "Book")) :block/alias
                        (:db/id (db/get-case-page "Bk"))]])))

(deftest find-tag-ignores-case
  (load-graph!)
  (testing "#reading, #READING and #Reading are the tag Reading"
    (doseq [typed ["Reading" "reading" "READING" " Reading "]]
      (is (= "Reading" (:block/title (tag-pill/find-tag typed))) typed)))
  (testing "an alias stands for its tag"
    (is (= "Book" (:block/title (tag-pill/find-tag "bk")))))
  (testing "a plain page isn't a tag"
    (is (nil? (tag-pill/find-tag "Essay")))
    (is (nil? (tag-pill/find-tag "Nothing here"))))
  (testing "built-in tags are found too"
    (is (= :logseq.class/Task (:db/ident (tag-pill/find-tag "task"))))
    (is (= :logseq.class/Journal (:db/ident (tag-pill/find-tag "JOURNAL"))))))

(deftest find-plain-page-for-convert
  (load-graph!)
  (is (= "Essay" (:block/title (tag-pill/find-plain-page "essay"))))
  (is (nil? (tag-pill/find-plain-page "Reading")) "already a tag")
  (is (nil? (tag-pill/find-plain-page "Journal")) "built-in"))

(deftest find-page-not-tag-covers-every-page
  (load-graph!)
  (is (= "Essay" (:block/title (tag-pill/find-page-not-tag "essay"))) "a page of one's own")
  (is (tag-pill/can-become-tag? (tag-pill/find-page-not-tag "Essay")))
  (is (nil? (tag-pill/find-page-not-tag "Reading")) "a tag")
  (is (nil? (tag-pill/find-page-not-tag "Nothing here")))
  (testing "a built-in page can't become a tag, yet a #Contents makes no tag beside it"
    (let [contents (tag-pill/find-page-not-tag "Contents")]
      (is (= "Contents" (:block/title contents)))
      (is (not (tag-pill/can-become-tag? contents)))
      (is (nil? (tag-pill/find-plain-page "Contents"))))))

(deftest find-page-is-the-page-a-title-opens
  (load-graph!)
  (testing "a page or a tag of that title, in any case"
    (is (= "Essay" (:block/title (tag-pill/find-page "essay"))))
    (is (= "Essay" (:block/title (tag-pill/find-page " Essay "))))
    (is (= "Reading" (:block/title (tag-pill/find-page "READING")))))
  (testing "only a whole title"
    (is (nil? (tag-pill/find-page "Ess")))
    (is (nil? (tag-pill/find-page ""))))
  (testing "not a page in the recycle bin"
    (outliner-page/delete! (db/get-db test-helper/test-db false)
                           (:block/uuid (db/get-case-page "Bk")) {})
    (is (nil? (tag-pill/find-page "Bk")))))

(deftest load-names-asks-the-worker-past-a-property-of-the-name
  (test-helper/load-test-files
   {:properties {:website {:logseq.property/type :default :block/title "Website"}}
    :pages-and-blocks [{:page {:block/title "Essay"}}]})
  (let [asked (atom [])]
    ;; asked at once; what the worker answers doesn't matter here
    (with-redefs [db-async/<get-block (fn [_repo k _opts]
                                        (swap! asked conj [:by-name k])
                                        (p/resolved nil))
                  db-async/<q (fn [_repo _opts query & inputs]
                                (swap! asked conj (into [:query query] inputs))
                                (p/resolved nil))]
      (tag-pill/<load-names! {:*loads (atom {})} ["Website" "essay" "Nowhere"]))
    (testing "a name nothing here has is asked by name; Essay is here"
      (is (= [[:by-name "nowhere"]] (filter #(= :by-name (first %)) @asked))))
    (testing "a name only a property has is asked past the property"
      ;; by name, the main thread would hand the worker the property's uuid
      (let [[[_ query & inputs]] (filter #(= :query (first %)) @asked)
            conn (db/get-db test-helper/test-db false)]
        (is (= ["website"] inputs))
        ;; the worker's db: the property, and a page of that name
        (outliner-page/create! conn "Website" {})
        (is (= [["Website" false]]
               (map (fn [{:keys [db/id]}]
                      (let [e (d/entity @conn id)]
                        [(:block/title e) (boolean (ldb/property? e))]))
                    (apply d/q query @conn inputs))))))))

(deftest reserved-tags
  (load-graph!)
  (testing "nothing is tagged with these by hand, in any case"
    (doseq [typed ["Journal" "journal" "Page" "page" "Tag" "Property" "Whiteboard" "Asset"]]
      (is (some? (tag-pill/reserved-tag typed)) typed)))
  (testing "built-ins a page can have, and user tags, are fine"
    (doseq [typed ["Task" "task" "Card" "Query" "Reading" "Fresh"]]
      (is (nil? (tag-pill/reserved-tag typed)) typed))))

(deftest alias-row-keeps-its-count
  (load-graph!)
  (let [book (db/get-case-page "Book")
        catalog (tag-tokens/index-tags [{:db/id (:db/id book) :block/uuid (:block/uuid book)
                                         :block/title "Book" :page-count 5}])
        rows (#'tag-pill/picker-rows catalog "bk")]
    (is (= ["Book"] (map :block/title rows)) "the tag Bk is an alias of, and no New tag: bk")
    (is (= 5 (:page-count (first rows))) "with the tag's count")))

(deftest same-page-through-aliases
  (load-graph!)
  (let [book (db/get-case-page "Book")
        bk (db/get-case-page "Bk")
        essay (db/get-case-page "Essay")]
    (is (tag-pill/same-page? book book))
    (is (tag-pill/same-page? book bk) "Bk is an alias of Book")
    (is (tag-pill/same-page? bk book) "either way round")
    (is (not (tag-pill/same-page? book essay)))
    (is (not (tag-pill/same-page? nil book)))))

(defn- picker-model
  "The picker's model with `value` typed and the caret at its end (or
   `:caret`), the picker open (a typed `#` opens it) unless `:open? false`."
  [value catalog & {:keys [open? composing? caret] :or {open? true composing? false}}]
  (let [ctx (tag-pill/init-ctx {:*input (atom value)
                                :input-ref (atom nil)
                                :set-input! (fn [_value])})]
    (reset! (:*catalog ctx) catalog)
    (reset! (:*caret ctx) (or caret (count value)))
    (reset! (:*open? ctx) open?)
    (reset! (:*composing? ctx) composing?)
    (tag-pill/model ctx)))

(deftest a-hash-with-no-name-hangs-no-popover-over-the-results
  (load-graph!)
  (let [reading (db/get-case-page "Reading")
        catalog (tag-tokens/index-tags [{:db/id (:db/id reading) :block/uuid (:block/uuid reading)
                                         :block/title "Reading" :page-count 2}])]
    (testing "a # just typed, whatever comes before it: its hint goes in the
              pill's empty name slot, and no popover hangs over a result row"
      (doseq [value ["#" "  #" "Rerun plan #" "#Reading #" "Notes #[["]]
        (let [m (picker-model value catalog)]
          (is (some? (:active m)) value)
          (is (:hint? m) value)
          (is (not (:popover? m)) value))))
    (testing "once the tag has a name, the popover lists its rows"
      (doseq [[value titles] [["#reading" ["Reading"]]
                              ["Rerun plan #rea" ["Reading" "New tag: rea"]]
                              ["Rerun plan #w" ["New tag: w"]]]]
        (let [m (picker-model value catalog)]
          (is (not (:hint? m)) value)
          (is (:popover? m) value)
          (is (= titles (map #(or (:block/title %) (:label %)) (:rows m))) value))))
    (testing "a built-in tag hangs its message"
      (let [m (picker-model "Notes #Journal" catalog)]
        (is (some? (:reserved m)))
        (is (:popover? m))))
    (testing "a name with nothing to list hangs no empty popover: Contents is a
              page that can't become a tag"
      (let [m (picker-model "Notes #Contents" catalog)]
        (is (empty? (:rows m)))
        (is (not (:popover? m)))
        (is (not (:hint? m)))))
    (testing "closed (Esc) or composing, there's no hint either"
      (is (not (:hint? (picker-model "Rerun plan #" catalog :open? false))))
      (is (not (:hint? (picker-model "Rerun plan #" catalog :composing? true)))))
    (testing "with text after the token no hint is drawn: in the input's text
              flow it would push that text off the caret and clicks"
      ;; `#[[a]] hello`, the a deleted: the caret is between the brackets
      (let [m (picker-model "#[[]] hello" catalog :caret 3)]
        (is (some? (:active m)) "the picker is still on the empty tag")
        (is (not (:hint? m)))
        (is (not (:popover? m))))
      (let [m (picker-model "Notes #[[]] more" catalog :caret 9)]
        (is (some? (:active m)))
        (is (not (:hint? m))))
      (testing "but right at the end it is"
        (is (:hint? (picker-model "Notes #[[]]" catalog :caret 9))))
      (testing "only while the name is empty and the caret in its slot: the
                first character typed, [ too, takes it away"
        (is (:hint? (picker-model "#[[]]" catalog :caret 3)))
        (doseq [[value caret] [["#[" 2] ["#t" 2] ["#[[h]]" 4] ["#[[ ]]" 4] ["#[[]]" 5]]]
          (is (not (:hint? (picker-model value catalog :caret caret))) value)))
      (testing "a # typed before other words is no tag at all"
        (let [m (picker-model "Notes # hello" catalog :caret 7)]
          (is (nil? (:active m)))
          (is (not (:hint? m))))))))

(deftest ghost-goes-on-in-the-name-slot
  (load-graph!)
  (let [catalog (tag-tokens/index-tags [{:db/id 900001 :block/uuid (random-uuid)
                                         :block/title "Experiment" :page-count 3}
                                        {:db/id 900002 :block/uuid (random-uuid)
                                         :block/title "Fall 2026" :page-count 2}])]
    (testing "the rest of the chosen tag, right after the caret"
      (is (= "xperiment" (:ghost (picker-model "#E" catalog))))
      (is (= "xperiment" (:ghost (picker-model "Notes #E" catalog)))))
    (testing "#[[fall|]]: before the closing brackets the input already has"
      (is (= " 2026" (:ghost (picker-model "#[[fall]]" catalog :caret 7))))
      (is (= " 2026]]" (:ghost (picker-model "#[[fall" catalog))) "an open tag gets them too"))
    (testing "only what the tag writes: #[[e]] doesn't complete to #Experiment"
      (is (nil? (:ghost (picker-model "#[[e]]" catalog :caret 4)))))
    (testing "none with the caret elsewhere, or text after the tag"
      (is (nil? (:ghost (picker-model "#[[fall]]" catalog))))
      (is (nil? (:ghost (picker-model "#[[fall]] x" catalog :caret 7))))
      (is (nil? (:ghost (picker-model "#E x" catalog :caret 2)))))
    (testing "the placeholder and a ghost never share the slot"
      (let [m (picker-model "#" catalog)]
        (is (:hint? m))
        (is (nil? (:ghost m)))))))

(defn- picker-ctx
  "A tag pill context with the tags Reading and Book in its catalog."
  []
  (let [ctx (tag-pill/init-ctx {:*input (atom "")
                                :input-ref (atom nil)
                                :set-input! (fn [_])})]
    (reset! (:*catalog ctx)
            (tag-tokens/index-tags
             (for [title ["Reading" "Book"]
                   :let [tag (db/get-case-page title)]]
               {:db/id (:db/id tag) :block/uuid (:block/uuid tag) :block/title title})))
    ctx))

(defn- type!
  "`value` in the input with the caret at its end, the picker `open?`."
  [ctx value open?]
  (reset! (:*input ctx) value)
  (reset! (:*caret ctx) (count value))
  (reset! (:*open? ctx) open?))

(defn- footer-keys
  [ctx]
  (mapv first (#'tag-pill/key-hints (tag-pill/model ctx))))

(deftest omnibox-recedes-while-the-picker-is-up
  (load-graph!)
  (let [ctx (picker-ctx)]
    (testing "open on `#rea`: the list recedes, and the footer too, as ↵ picks Reading"
      (type! ctx "Plan #rea" true)
      (is (= "Reading" (:block/title (:chosen (tag-pill/model ctx)))))
      (is (tag-pill/picking? ctx))
      (is (tag-pill/picks-on-enter? ctx))
      (is (= ["{1} choose" "{1} add" "{1} keep as text"] (footer-keys ctx))))
    (testing "closed (Esc, a pick, the `#` deleted): both are back"
      (type! ctx "Plan #rea" false)
      (is (not (tag-pill/picking? ctx)))
      (is (not (tag-pill/picks-on-enter? ctx)))
      (type! ctx "Plan " true)
      (is (not (tag-pill/picking? ctx)))
      (is (not (tag-pill/picks-on-enter? ctx))))
    (testing "while an IME composes the picker hides, and so does the dim"
      (type! ctx "Plan #rea" true)
      (reset! (:*composing? ctx) true)
      (is (not (tag-pill/picking? ctx)))
      (is (not (tag-pill/picks-on-enter? ctx)))
      (reset! (:*composing? ctx) false))
    (testing "on New tag, ↵ creates and → doesn't: the footer says ↵ create"
      (type! ctx "Plan #rea" true)
      (reset! (:*idx ctx) 1)
      (is (:new-tag? (:chosen (tag-pill/model ctx))))
      (is (tag-pill/picks-on-enter? ctx))
      (is (= ["{1} choose" "{1} create" "{1} keep as text"] (footer-keys ctx)))
      (reset! (:*idx ctx) 0))
    (testing "the token typed out in full (`#Reading`): its tag is the chosen row and ↵ adds it, as any tag (no ⇥: nothing left to complete); the list and footer recede alike"
      (type! ctx "Plan #Reading" true)
      (is (tag-pill/picking? ctx))
      (is (= "Reading" (:block/title (:chosen (tag-pill/model ctx)))))
      (is (nil? (:ghost (tag-pill/model ctx))))
      (is (tag-pill/picks-on-enter? ctx))
      (is (tag-pill/recedes? ctx))
      (is (= ["{1} add" "{1} keep as text"] (footer-keys ctx))))
    (testing "New tag, the same"
      (type! ctx "Plan #Zzq" true)
      (is (:new-tag? (:chosen (tag-pill/model ctx))))
      (is (tag-pill/recedes? ctx)))
    (testing "list and footer stay marked through the close until the popover is gone (cmdk.css times the dim by it)"
      (type! ctx "Plan #rea" true)
      (is (tag-pill/recedes? ctx))
      ;; what the mounted popover records
      (reset! (:*recede ctx) true)
      ;; closed (↵, Esc): its popover leaves in a later commit
      (type! ctx "Plan #Reading " false)
      (is (tag-pill/recedes? ctx))
      ;; gone
      (reset! (:*recede ctx) false)
      (is (not (tag-pill/recedes? ctx))))))

(deftest a-tag-decision-lives-in-the-picker-alone
  (load-graph!)
  (let [ctx (picker-ctx)
        essay (db/get-case-page "Essay")]
    (testing "`eded #essay`, Essay a page: the picker offers Convert, ↵ alone converts, and the list doesn't"
      (type! ctx "eded #essay" true)
      (is (:convert-page-to-tag? (:chosen (tag-pill/model ctx))))
      (is (tag-pill/picks-on-enter? ctx))
      (is (nil? (:ghost (tag-pill/model ctx))) "no grey completion, so ⇥ and → have none to take")
      (is (= ["{1} convert" "{1} keep as text"] (footer-keys ctx)))
      (is (not (tag-pill/list-offers-convert? ctx essay))))
    (testing "the picker never opened (pasted), or closed by typing on: the list offers it"
      (type! ctx "eded #essay" false)
      (is (tag-pill/list-offers-convert? ctx essay))
      (type! ctx "eded #essay " true)
      (is (tag-pill/list-offers-convert? ctx essay)))
    (testing "Esc turned it down: the list doesn't offer it again"
      (type! ctx "eded #essay" true)
      (#'tag-pill/decline! ctx)
      (type! ctx "eded #essay" false)
      (is (not (tag-pill/list-offers-convert? ctx essay)))
      (type! ctx "eded #essay notes" false)
      (is (not (tag-pill/list-offers-convert? ctx essay)) "typing on past it"))
    (testing "…until `#essay` leaves the input: typed afresh, it's offered again"
      (#'tag-pill/forget-declined! ctx "eded #ess")
      (type! ctx "eded #essay" false)
      (is (tag-pill/list-offers-convert? ctx essay)))
    (testing "Esc on a picker without Convert turns nothing down"
      (type! ctx "eded #rea" true)
      (#'tag-pill/decline! ctx)
      (type! ctx "eded #essay" false)
      (is (tag-pill/list-offers-convert? ctx essay)))))

(deftest esc-turns-down-a-new-tag-as-it-does-convert
  (load-graph!)
  (let [ctx (picker-ctx)
        essay (db/get-case-page "Essay")]
    (testing "`#zzq`: the picker offers New tag, and the list doesn't while it's up"
      (type! ctx "#zzq" true)
      (is (:new-tag? (:chosen (tag-pill/model ctx))))
      (is (not (tag-pill/list-offers-new-tag? ctx "zzq"))))
    (testing "the picker never opened (pasted): the list offers it"
      (type! ctx "#zzq" false)
      (is (tag-pill/list-offers-new-tag? ctx "zzq")))
    (testing "Esc turned it down: the list doesn't offer it again, in any case"
      (type! ctx "#zzq" true)
      (#'tag-pill/decline! ctx)
      (type! ctx "#zzq" false)
      (is (not (tag-pill/list-offers-new-tag? ctx "zzq")))
      (is (not (tag-pill/list-offers-new-tag? ctx "ZZQ")))
      (is (tag-pill/list-offers-new-tag? ctx "zzqr") "only the name turned down"))
    (testing "…until the token's text changes: a letter typed or deleted offers it again"
      (#'tag-pill/forget-declined! ctx "#zzqr")
      (is (tag-pill/list-offers-new-tag? ctx "zzqr"))
      (type! ctx "#zzq" false)
      (is (tag-pill/list-offers-new-tag? ctx "zzq") "deleted back to it, the name is new again")
      (type! ctx "#zzq" true)
      (#'tag-pill/decline! ctx)
      (#'tag-pill/forget-declined! ctx "#zz")
      (type! ctx "#zz" false)
      (is (tag-pill/list-offers-new-tag? ctx "zz"))
      (type! ctx "#zzq" false)
      (is (tag-pill/list-offers-new-tag? ctx "zzq")))
    (testing "Esc on a picker without New tag turns nothing down"
      (type! ctx "#rea" true)
      (#'tag-pill/decline! ctx)
      (type! ctx "#zzq" false)
      (is (tag-pill/list-offers-new-tag? ctx "zzq")))
    (testing "the Convert decline still works beside it"
      (type! ctx "#essay #zzq" true)
      (#'tag-pill/decline! ctx)
      (type! ctx "#essay" true)
      (#'tag-pill/decline! ctx)
      (type! ctx "#essay #zzq" false)
      (is (not (tag-pill/list-offers-new-tag? ctx "zzq")))
      (is (not (tag-pill/list-offers-convert? ctx essay)))
      (#'tag-pill/forget-declined! ctx "#essay #zzqx")
      (is (not (tag-pill/list-offers-convert? ctx essay)) "Essay still named")
      (is (tag-pill/list-offers-new-tag? ctx "zzq")))))

(defn- key-down
  "A keydown of `k` that records whether it was stopped."
  [k & {:keys [shift? meta? ctrl? repeat? composing?]}]
  (let [^js e #js {:key k
                   :shiftKey (boolean shift?)
                   :metaKey (boolean meta?)
                   :ctrlKey (boolean ctrl?)
                   :altKey false
                   :repeat (boolean repeat?)
                   :isComposing (boolean composing?)
                   :keyCode (if composing? 229 13)
                   :stopped false}]
    (set! (.-preventDefault e) #(set! (.-stopped e) true))
    (set! (.-stopPropagation e) (fn []))
    e))

(deftest enter-is-never-the-omniboxs-while-the-picker-shows
  (load-graph!)
  (let [ctx (picker-ctx)
        ctx (assoc ctx :set-input! #(reset! (:*input ctx) %))
        ;; [whether the picker took it, whether it was stopped]
        enter! (fn [& opts]
                 (let [^js e (apply key-down "Enter" opts)]
                   [(tag-pill/keydown! ctx e) (.-stopped e)]))]
    (doseq [[state value after]
            [["a tag typed out in full: its row is chosen, ↵ adds it" "Plan #Reading" "Plan #Reading "]
             ["a tag part typed: ↵ adds the chosen one" "Plan #rea" "Plan #Reading "]
             ["a new tag: ↵ makes it" "Plan #Zzq" "Plan #Zzq "]
             ["a built-in tag's message, no row: ↵ keeps the text, as Esc" "Plan #Journal" "Plan #Journal"]]]
      (testing state
        (type! ctx value true)
        (is (:popover? (tag-pill/model ctx)))
        (is (= [true true] (enter!)) "the picker's ↵, the Omnibox's never sees it")
        (is (= after @(:*input ctx)))
        (is (not @(:*open? ctx)) "the picker is closed")
        (is (not (tag-pill/picking? ctx)) "the Omnibox is back, its ↵ button too")
        (is (= [false false] (enter!)) "the next ↵ is the Omnibox's")))
    (testing "the footer says so: ↵ keeps the text where no row is chosen"
      (type! ctx "Plan #Journal" true)
      (is (not (tag-pill/picks-on-enter? ctx)))
      (is (= ["{1} keep as text"] (footer-keys ctx)))
      (type! ctx "Plan #Reading" true)
      (is (tag-pill/picks-on-enter? ctx))
      (is (= ["{1} add" "{1} keep as text"] (footer-keys ctx))))
    (testing "⇧↵ and ⌘↵ alike: the chosen row is picked, a message closes, the Omnibox's sidebar keys wait for the next"
      (doseq [mods [[:shift? true] [:meta? true] [:ctrl? true]]]
        (type! ctx "Plan #Reading" true)
        (is (= [true true] (apply enter! mods)) (str mods))
        (is (= "Plan #Reading " @(:*input ctx)))
        (type! ctx "Plan #Journal" true)
        (is (= [true true] (apply enter! mods)) (str mods))
        (is (= "Plan #Journal" @(:*input ctx)))
        (is (not @(:*open? ctx)))
        (is (= [false false] (apply enter! mods)) (str mods))))
    (testing "a ↵ held on from the picker's (key repeat) is its too; a fresh ↵ is the Omnibox's"
      (type! ctx "Plan #Reading" true)
      (is (= [true true] (enter!)))
      (is (= [true true] (enter! :repeat? true)))
      (is (= [true true] (enter! :repeat? true)))
      (is (= "Plan #Reading " @(:*input ctx)))
      (is (= [false false] (enter!)))
      (is (= [false false] (enter! :repeat? true)) "held on from the Omnibox's, the Omnibox's"))
    (testing "closed, its copy still fading out where it was: ↵ is the picker's and changes nothing; once it's gone, the Omnibox's"
      (type! ctx "Plan #Reading " false)
      (reset! (:*exiting ctx) #js {})
      (is (= [true true] (enter!)))
      (is (= "Plan #Reading " @(:*input ctx)))
      (reset! (:*exiting ctx) nil)
      (is (= [false false] (enter!))))
    (testing "an IME's ↵ commits its composition: neither taken nor stopped, the picker left as it was"
      (type! ctx "Plan #rea" true)
      (is (= [false false] (enter! :composing? true)))
      (is (= "Plan #rea" @(:*input ctx)))
      (is @(:*open? ctx)))
    (testing "nothing of the picker on screen (a `#` with no name yet): ↵ is the Omnibox's, as its ↵ button says"
      (type! ctx "Plan #" true)
      (is (not (:popover? (tag-pill/model ctx))))
      (is (= [false false] (enter!)))
      (is (not @(:*open? ctx))))))
