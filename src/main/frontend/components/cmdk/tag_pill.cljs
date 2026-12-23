(ns frontend.components.cmdk.tag-pill
  "Omnibox `#tag` pills. The input stays a plain native input; a colour layer
   behind it redraws the text with `#tag` tokens in Logseq's tag style, and
   the shared combobox opens under the input to pick a tag for the token at
   the caret.

   Everything here works off a context map from `init-ctx`, so the Omnibox
   owns the input and its keys and this namespace only reads and rewrites it."
  (:require [clojure.string :as string]
            [datascript.core :as d]
            [frontend.components.cmdk.tag-tokens :as tag-tokens]
            [frontend.components.combobox :as combobox]
            [frontend.components.combobox.item-renderer :as item-renderer]
            [frontend.components.icon :as icon-component]
            [frontend.context.i18n :as i18n :refer [t]]
            [frontend.db :as db]
            [frontend.db.async :as db-async]
            [frontend.db.model :as db-model]
            [frontend.handler.db-based.page :as db-page-handler]
            [frontend.state :as state]
            [frontend.util :as util]
            [goog.object :as gobj]
            [io.factorhouse.hsx.core :as hsx]
            [logseq.common.util :as common-util]
            [logseq.db :as ldb]
            [logseq.shui.hooks :as hooks]
            [logseq.shui.popup.core :as shui-popup]
            [logseq.shui.ui :as shui]
            [promesa.core :as p]))

(def ^:private max-rows 8)

(defn init-ctx
  "Tag pill state for one Omnibox. `*input` and `input-ref` are the
   Omnibox's own atoms; `set-input!` rewrites the input value (fn [value]);
   `enabled?` (fn []) says whether `#` makes pills at all (not while moving
   blocks, where the text only searches)."
  [{:keys [*input input-ref set-input! enabled?]}]
  (let [id (str (random-uuid))]
    {:*input *input
     :input-ref input-ref
     :set-input! set-input!
     :enabled? (or enabled? (constantly true))
     ;; per Omnibox: the modal and the sidebar search can both be open
     :popup-id (keyword "cmdk-tag-picker" id)
     :listbox-id (str "cmdk-tag-picker-" id)
     :*open? (atom false)
     ;; the input's combobox state while the popover is up: the picker's
     ;; listbox and chosen option (the Omnibox draws it on the input)
     :*aria (atom nil)
     ;; whether the Omnibox (its list and its footer) recedes behind the
     ;; popover: set while it picks, kept through its close until it's gone
     ;; (cmdk.css times the dim by the popover)
     :*recede (atom false)
     ;; the popover's copy taken as it hides, and the one still fading out
     ;; where it was (see `stash-exit!`)
     :*exit (atom nil)
     :*exiting (atom nil)
     ;; whether the last ↵ pressed was the picker's: a ↵ held on from it
     ;; (key repeat) is too, never the Omnibox's
     :*enter-held? (atom false)
     :*composing? (atom false)
     :*caret (atom 0)
     :*idx (atom 0)
     ;; what the status line last said a pick did ("Read tag added")
     :*announcement (atom nil)
     ;; lower-cased names whose "Convert … to tag" or "New tag" Esc turned
     ;; down, while a `#name` in the input still names them
     :*declined (atom #{})
     :*catalog (atom nil)
     ;; the db's max-tx when the catalog was read
     :*catalog-tx (atom nil)
     :*model-cache (atom nil)
     :*typo-cache (atom nil)
     ;; page names asked of the worker: lower-cased name → promise
     :*loads (atom {})
     ;; bumped when a load brought a page in, so what was worked out anew
     :*loaded (atom 0)
     :*load-timer (atom nil)}))

(defn enabled?
  [ctx]
  ((:enabled? ctx)))

;; Names ----------------------------------------------------------------------

(defn- pages-named
  "Every page called `title`, ignoring case: the exact spelling first, then
   the oldest."
  [title]
  (let [title (string/trim (or title ""))]
    (when-let [db (when-not (string/blank? title) (db/get-db))]
      (->> (d/datoms db :avet :block/name (common-util/page-name-sanity-lc title))
           (map #(d/entity db (:e %)))
           (remove ldb/recycled?)
           (sort-by (juxt #(not= title (:block/title %)) :db/id))))))

(defn find-tag
  "The tag `tag-name` names, ignoring case: a tag of that name, or the tag
   it is an alias of. Built-in tags too."
  [tag-name]
  (let [pages (pages-named tag-name)]
    (or (first (filter ldb/class? pages))
        (some #(first (filter ldb/class? (:block/_alias %))) pages))))

(defn can-become-tag?
  "Whether `page` can be turned into a tag, as the editor's \"Convert … to
   tag\" row offers: a page of the user's own, not in a namespace."
  [page]
  (and (ldb/internal-page? page)
       (not (ldb/class? page))
       (nil? (:block/parent page))
       (not (ldb/built-in? page))))

(defn find-plain-page
  "A page (not a tag) called `title` that can become a tag."
  [title]
  (first (filter can-become-tag? (pages-named title))))

(defn find-page-not-tag
  "A page (not a tag) called `title`: one that can become a tag first, else
   any (built-in or in a namespace). A `#title` stands for no new tag then,
   as in the editor's # popup, so no tag doubles the page."
  [title]
  (or (find-plain-page title)
      (first (filter #(and (ldb/internal-page? %) (not (ldb/class? %)))
                     (pages-named title)))))

(defn find-page
  "The page called `title` that its search lists (not a hidden or internal
   one), a tag's too: the exact spelling first, then the oldest."
  [title]
  (first (filter #(and (ldb/page? %)
                       (not (ldb/hidden? %))
                       (not (and (ldb/built-in? %) (ldb/private-built-in-page? %))))
                 (pages-named title))))

(defn same-page?
  "Whether `a` and `b` are one page, or one is an alias of the other."
  [a b]
  (boolean
   (and a b
        (or (= (:db/id a) (:db/id b))
            (some #(= (:db/id %) (:db/id b)) (:block/alias a))
            (some #(= (:db/id %) (:db/id a)) (:block/alias b))))))

(defn reserved-tag
  "The built-in tag `tag-name` names when nothing can be tagged with it by
   hand (Page, Journal, Tag …), or nil."
  [tag-name]
  (when-let [tag (find-tag tag-name)]
    (when (or (contains? ldb/private-tags (:db/ident tag))
              (= :logseq.class/Root (:db/ident tag)))
      tag)))

;; Loading pages --------------------------------------------------------------

(defn names-in
  "The names `value` looks up: its tags, and the title they go on."
  [value]
  (let [tokens (tag-tokens/parse value)
        title (tag-tokens/strip-tags value)]
    (cond-> (keep #(when (tag-tokens/tag-token? %) (string/trim (:name %))) tokens)
      (and (seq tokens) (not (string/blank? title))) (conj title))))

(declare model)

(defn- row-keys
  [rows]
  (map (juxt :db/id :label :convert-page-to-tag?) rows))

(defn- page-loaded!
  "A load brought a page in: work things out again. Should the picker's rows
   change under its highlight (an alias's tag shows up), the highlight goes
   back to the top rather than onto another tag."
  [{:keys [*loaded *open? *idx] :as ctx}]
  (let [before (when @*open? (row-keys (:rows (model ctx))))]
    (swap! *loaded inc)
    (when (and @*open? (not= before (row-keys (:rows (model ctx)))))
      (reset! *idx 0))))

(defn- <load-name!
  "The page named `k` (lower-cased), brought in from the worker: by name, as
   the editor's `#` popup asks. Not when a property here has that name,
   though: <get-block would take the property for the name before asking,
   so the worker is asked for the name's other pages outright."
  [repo k]
  (if (seq (pages-named k))
    (-> (db-async/<q repo {:transact-db? true}
                     '[:find [(pull ?p [*]) ...]
                       :in $ ?name
                       :where
                       [?p :block/name ?name]
                       (not [?p :block/tags :logseq.class/Property])]
                     k)
        (p/then #(some-> (first %) :db/id db/entity)))
    (db-async/<get-block repo k {:children? false})))

(defn <load-names!
  "Bring the pages `names` name into the main thread's db, as the editor's
   `#` popup does: it holds every tag but not every page, so an alias or a
   page to turn into a tag only resolves once loaded. A name already there
   isn't asked (a load is a transaction, which would make the tag list look
   changed); others are asked once. Resolves when all have answered. A
   property doesn't count: they're all held, so one of that name says
   nothing of a page that isn't."
  [{:keys [*loads] :as ctx} names]
  (if-let [repo (state/get-current-repo)]
    (let [ks (->> names
                  (map common-util/page-name-sanity-lc)
                  (remove string/blank?)
                  distinct
                  (remove #(some (complement ldb/property?) (pages-named %))))
          fresh (remove @*loads ks)]
      (doseq [k fresh]
        (swap! *loads assoc k
               (-> (<load-name! repo k)
                   (p/then (fn [page] (when page (page-loaded! ctx)) page))
                   (p/catch (constantly nil)))))
      (p/all (map @*loads ks)))
    (p/resolved nil)))

(defn- load-names-soon!
  "Load the names in the input once typing pauses."
  [{:keys [*input *load-timer] :as ctx}]
  (some-> @*load-timer js/clearTimeout)
  (reset! *load-timer
          (js/setTimeout #(<load-names! ctx (names-in @*input)) 150)))

;; Tag catalog ----------------------------------------------------------------

(defn- tag-keys
  [tags]
  (map (juxt :db/id :block/title) tags))

(defn- load-catalog-now!
  [{:keys [*catalog *catalog-tx]} repo]
  (let [tx @*catalog-tx
        old @*catalog
        titles (->> (db-model/get-all-classes repo {:except-root-class? true})
                    (map #(select-keys % [:db/id :block/uuid :block/title]))
                    (remove (comp string/blank? :block/title))
                    ;; a tag that can't be typed (`]]` in its name) can't be picked
                    (filter (comp tag-tokens/->text :block/title)))
        tags (if (= (tag-keys titles) (tag-keys old))
               old
               ;; on a reload, keep the counts we had until the new ones arrive
               (let [known-counts (into {} (map (juxt :db/id :page-count)) old)]
                 (reset! *catalog
                         (mapv #(if-let [n (known-counts (:db/id %))] (assoc % :page-count n) %)
                               (tag-tokens/index-tags titles)))))]
    (p/let [counts (db-async/<q repo {:transact-db? false}
                                '[:find ?t (count ?p)
                                  :where
                                  [?t :block/tags :logseq.class/Tag]
                                  [?p :block/tags ?t]
                                  [?p :block/name]
                                  (not [?p :logseq.property/deleted-at])])]
      ;; only the latest read's counts (an older one may answer last)
      (when (= tx @*catalog-tx)
        (let [by-id (into {} counts)
              current @*catalog]
          (when (and (= (tag-keys current) (tag-keys tags))
                     (not-every? #(= (:page-count %) (get by-id (:db/id %) 0)) current))
            (reset! *catalog (mapv #(assoc % :page-count (get by-id (:db/id %) 0)) current))))))))

(defn load-catalog!
  "Every tag, with how many pages it tags. Titles come from the main thread
   right away; the counts arrive from the worker. An unchanged list keeps
   the catalog as it is, so what's indexed and cached from it stays.
   `:if-changed?` skips the read when the db hasn't changed since the last."
  [{:keys [*catalog-tx] :as ctx} & {:keys [if-changed?]}]
  (when-let [repo (state/get-current-repo)]
    (let [tx (:max-tx (db/get-db repo))]
      (when-not (and if-changed? (some? tx) (= tx @*catalog-tx))
        (reset! *catalog-tx tx)
        (load-catalog-now! ctx repo)))))

(defn sync-catalog!
  "Read the tag list, and the pages the tags and title name, once `value`
   holds a `#tag`: most searches never do."
  [ctx value]
  (when (and (enabled? ctx) (seq (tag-tokens/parse value)))
    (load-catalog! ctx :if-changed? true)
    (<load-names! ctx (names-in value))))

;; Model ----------------------------------------------------------------------

(defn tag-row?
  "Whether a picker row is an existing tag (not \"New tag\" or \"Convert\")."
  [row]
  (not (or (:new-tag? row) (:convert-page-to-tag? row))))

(defn- new-tag-prefix
  "The combobox's create-row lead, \"New tag:\", the Omnibox's own. The
   shared renderer finds create rows by it and draws the rest quoted."
  []
  (t :cmdk.create/new-tag))

(defn- with-icon
  [row]
  (assoc row :icon (or (some-> (db/entity (:db/id row)) icon-component/get-node-icon)
                       "hash")))

(defn- picker-rows
  "Popover rows for the token text `q`: matching tags, then \"Convert … to
   tag\" or \"New tag: …\" last so ↵ never makes a tag by accident. A name
   that already is a tag (any case, or an alias), a built-in that can't be
   used, or a page that can't become a tag gets no \"New tag\"."
  [catalog q]
  (let [q (string/trim (or q ""))]
    (when-not (string/blank? q)
      (let [reserved (reserved-tag q)
            tag (when-not reserved (find-tag q))
            ranked (tag-tokens/rank q catalog)
            ranked (if (and tag
                            (not-any? #(= (:db/id %) (:db/id tag)) ranked)
                            (tag-tokens/->text (:block/title tag)))
                     ;; an alias (its tag's count from the list), or a tag
                     ;; made since the list was read
                     (cons (assoc (or (some #(when (= (:db/id %) (:db/id tag)) %) catalog)
                                      {:db/id (:db/id tag) :block/uuid (:block/uuid tag)
                                       :block/title (:block/title tag)})
                                  :match 0)
                           ranked)
                     ranked)
            rows (mapv with-icon (take max-rows ranked))
            exact? (or tag reserved (some #(zero? (:match %)) rows))
            page (when-not exact? (find-plain-page q))]
        (cond-> rows
          page
          (conj {:block/uuid (:block/uuid page)
                 :block/title (:block/title page)
                 :convert-page-to-tag? true
                 :friendly-title (t :page.convert/page-to-tag-action (:block/title page))})

          (and (not exact?) (not page) (not (find-page-not-tag q)))
          (conj {:label (str (new-tag-prefix) " " q)
                 :new-tag? true
                 :tag-name q}))))))

(defn existing-tag?
  [tag-name]
  (some? (find-tag tag-name)))

(defn- typo-in
  "The first #tag in `value` that names no tag but looks like a typo of one:
   {:token :tag}. Kept until the text or the catalog changes: the scan
   touches every tag."
  [{:keys [*typo-cache *loaded]} value tokens catalog]
  (let [[value' catalog' loaded' typo] @*typo-cache
        loaded @*loaded]
    (if (and (= value value') (identical? catalog catalog') (= loaded loaded'))
      typo
      (let [typo (some (fn [token]
                         (when (and (tag-tokens/tag-token? token)
                                    (not (existing-tag? (:name token))))
                           (when-let [tag (tag-tokens/did-you-mean (:name token) catalog)]
                             {:token token :tag tag})))
                       tokens)]
        (reset! *typo-cache [value catalog loaded typo])
        typo))))

(defn- compute-model
  [ctx value caret open? composing? idx _loaded tags-on? catalog]
  (let [tokens (tag-tokens/parse value)
        active (when (and open? (not composing?))
                 (tag-tokens/token-at-caret tokens caret value))
        ;; what was typed of it, up to the caret past `.`s (`#Node.`)
        typed (when active
                (subs value (inc (:start active)) (max (:end active) (or (:reach active) 0))))
        q (some-> active :name string/trim)
        rows (when active (picker-rows catalog q))
        idx (if (seq rows) (min idx (dec (count rows))) 0)
        chosen (nth rows idx nil)
        ghost (when (and active (some? chosen) (tag-row? chosen))
                (cond
                  (= caret (or (:reach active) (:end active)) (count value))
                  (tag-tokens/ghost-suffix typed (:block/title chosen))

                  ;; `#[[fall|]]`: the name goes on before its closing
                  ;; brackets, which the input already has
                  (and (:bracket? active) (:closed? active)
                       (= (:end active) (count value))
                       (= caret (- (:end active) 2)))
                  (some-> (tag-tokens/ghost-suffix (subs value (inc (:start active)) caret)
                                                   (:block/title chosen))
                          (string/replace #"\]\]$" "")
                          not-empty)))
        reserved (when active (reserved-tag q))
        typo (when (and tags-on? (not active)) (typo-in ctx value tokens catalog))]
    {:value value
     :caret caret
     :composing? composing?
     :tokens tokens
     :active active
     :typed typed
     :q q
     :rows rows
     :idx idx
     :chosen chosen
     :ghost ghost
     ;; A tag with no name yet (`#`, `#[[]]`) has nothing to list: its
     ;; hint is drawn in the pill's empty name slot, never in a popover over
     ;; the results. Only with the caret in that slot and nothing after the
     ;; tag: the pill drawn with it is wider, and would cover what follows.
     :hint? (boolean (and active
                          (= "" (:name active))
                          (= caret (+ (:start active) (if (:bracket? active) 3 1)))
                          (= (:end active) (count value))))
     ;; the popover hangs only with rows, or a built-in tag's message
     :popover? (boolean (and active (or (seq rows) reserved)))
     :reserved reserved
     :typo typo
     ;; ⇥ swaps it only from in or right after the misspelt tag
     :typo-at-caret? (boolean (when-let [{:keys [start end]} (:token typo)]
                                (< start caret (inc end))))}))

(defn model
  "What the input, layer, popover and footer show right now. The layer,
   popover, footer, create row and key handler all ask on every keystroke, so
   the last answer is kept until one of its inputs changes."
  [{:keys [*input *open? *composing? *caret *idx *loaded *catalog *model-cache] :as ctx}]
  (let [enabled (enabled? ctx)
        k [(or @*input "") @*caret (and @*open? enabled) @*composing? @*idx @*loaded enabled]
        catalog (or @*catalog [])
        [k' catalog' m] @*model-cache]
    (if (and (= k k') (identical? catalog catalog'))
      m
      (let [m (apply compute-model ctx (conj k catalog))]
        (reset! *model-cache [k catalog m])
        m))))

(defn picking?
  "Whether the picker is up for the token at the caret, so the results below
   only wait: none is highlighted, create rows show the text as typed, and
   the list recedes behind it."
  [ctx]
  (some? (:active (model ctx))))

(defn popover-up?
  "Whether the picker's popover is up (a tag with rows to list, or a
   built-in's message): the tag's own rows (Convert, Create tag) are its
   alone then."
  [ctx]
  (:popover? (model ctx)))

(defn picks-on-enter?
  "Whether ↵ picks in the picker: a row is chosen, the token's own tag too
   when it's typed out in full (↵ then writes it as a pill and closes the
   picker; the next ↵ is the Omnibox's). With no row (a built-in tag's
   message) ↵ keeps the text as typed instead, as Esc does: while the picker
   shows, ↵ is never the Omnibox's (see `keydown!`)."
  [ctx]
  (some? (:chosen (model ctx))))

;; The Omnibox marks its list and footer as behind the picker while it picks
;; and on until the popover is gone; cmdk.css dims them only while the
;; popover is on screen, so they fade with it in the same frame both ways
;; (the popover leaves in a later React commit than the picking state).

(defn recedes?
  "Whether the Omnibox is behind the picker: its list and its footer alike,
   the footer's ↵ button hidden, in any state the picker is up in (an exact
   tag too), so the two never part."
  [ctx]
  (or (picking? ctx) (true? @(:*recede ctx))))

;; Rewriting the input --------------------------------------------------------

(defn- input-el [ctx] @(:input-ref ctx))

(defn- token-at-caret
  [^js el]
  (let [value (.-value el)]
    (tag-tokens/token-at-caret (tag-tokens/parse value) (.-selectionStart el) value)))

(defn- set-caret!
  [ctx caret]
  (when-let [el (input-el ctx)]
    (.setSelectionRange el caret caret)
    (reset! (:*caret ctx) caret)))

(defn close!
  [ctx]
  (reset! (:*open? ctx) false))

(defn- open!
  [ctx]
  (when (enabled? ctx)
    ;; Tags made elsewhere since the Omnibox mounted (a sidebar search stays
    ;; mounted) show up from here on; an unchanged db costs nothing.
    (load-catalog! ctx :if-changed? true)
    (reset! (:*idx ctx) 0)
    (reset! (:*announcement ctx) nil)
    (reset! (:*open? ctx) true)))

(defn- write-tag!
  "Replace `token` with the tag `tag-name` and put the caret after it (and
   after a space, with `:space? true`). Typed into the input as an edit, so
   ⌘Z undoes it like any other."
  [ctx token tag-name & {:keys [space?]}]
  (let [^js el (input-el ctx)
        value (if el (.-value el) @(:*input ctx))
        [value' caret] (tag-tokens/replace-token value token tag-name :space? space?)
        ;; `#lec.` → `#Lecture.`: the caret stays past the `.` typed after it
        caret (+ caret (max 0 (- (or (:reach token) 0) (:end token))))
        text (subs value' (:start token) (- (count value') (- (count value) (:end token))))]
    (when-not (and el
                   (do (.focus el)
                       (.setSelectionRange el (:start token) (:end token))
                       (js/document.execCommand "insertText" false text))
                   (= value' (.-value el)))
      ((:set-input! ctx) value'))
    (reset! (:*idx ctx) 0)
    (set-caret! ctx caret)
    ;; Chrome doesn't scroll a programmatic caret into view
    (when (and el (= caret (count value')))
      (set! (.-scrollLeft el) (.-scrollWidth el)))))

(defn- through-typed
  "The active token, reaching to the caret when what was typed past its
   end (`#Node.`) is the start of `title` (`Node.js`), so writing the tag
   replaces it too."
  [{:keys [active typed]} title]
  (if (and (:reach active)
           (string/starts-with? (string/lower-case (or title "")) (string/lower-case typed)))
    (assoc active :end (:reach active))
    active))

(defn- choose!
  "Pick a popover row: an existing tag is written in its own spelling; a new
   tag keeps the typed text; converting a page makes it a tag. A space
   follows, so typing goes on outside the tag."
  [ctx row]
  (when-let [token (some-> (model ctx) (through-typed (:block/title row)))]
    (close! ctx)
    (reset! (:*announcement ctx)
            (if (:new-tag? row)
              (t :cmdk.tag-picker/new-tag-added (:tag-name row))
              (t :cmdk.tag-picker/tag-added (:block/title row))))
    (cond
      (:new-tag? row)
      (write-tag! ctx token (:tag-name row) :space? true)

      (:convert-page-to-tag? row)
      (when-let [page (db/entity [:block/uuid (:block/uuid row)])]
        (write-tag! ctx token (:block/title page) :space? true)
        (p/do!
         (db-page-handler/convert-page-to-tag! page)
         (load-catalog! ctx)))

      :else
      (write-tag! ctx token (:block/title row) :space? true))))

(defn swap-typo!
  "Switch the token a \"Did you mean\" row is about to its suggestion."
  [ctx]
  (when-let [{:keys [token tag]} (:typo (model ctx))]
    (write-tag! ctx token (:block/title tag))
    true))

;; Events ---------------------------------------------------------------------

(def ^:private reopen-input-types
  #{"deleteContentBackward" "deleteWordBackward" "deleteSoftLineBackward"
    "deleteHardLineBackward"})

(defn- decline!
  "Esc closed the picker: a \"Convert … to tag\" or \"New tag\" it offered
   was turned down, so the Omnibox's list doesn't offer it again."
  [ctx]
  (when-let [names (seq (keep #(cond
                                 (:convert-page-to-tag? %)
                                 (common-util/page-name-sanity-lc (:block/title %))

                                 (:new-tag? %)
                                 (common-util/page-name-sanity-lc (:tag-name %)))
                              (:rows (model ctx))))]
    (swap! (:*declined ctx) into names)))

(defn- keep-as-text!
  "Esc's \"keep as text\" (↵'s too, with no row chosen): the picker closes
   and the token stays as typed."
  [ctx]
  (decline! ctx)
  (close! ctx))

(defn- forget-declined!
  "Keep a turned-down Convert or New tag only while a `#name` in `value`
   names it: a `#test` typed afresh may be converted or made again."
  [ctx value]
  (when (seq @(:*declined ctx))
    (let [named (set (keep #(when (tag-tokens/tag-token? %)
                              (common-util/page-name-sanity-lc (string/trim (:name %))))
                           (tag-tokens/parse value)))]
      (swap! (:*declined ctx) #(into #{} (filter named) %)))))

(defn- declined?
  [ctx tag-name]
  (contains? @(:*declined ctx) (common-util/page-name-sanity-lc (string/trim tag-name))))

(defn list-offers-convert?
  "Whether the Omnibox's list may offer converting `page` to a tag: not
   while the picker's popover is up (Convert is its row then), nor once Esc
   there turned it down."
  [ctx page]
  (not (or (popover-up? ctx) (declined? ctx (:block/title page)))))

(defn list-offers-new-tag?
  "Whether the Omnibox's list may offer creating the tag `tag-name`: not
   while the picker's popover is up (New tag is its row then), nor once Esc
   there turned it down."
  [ctx tag-name]
  (not (or (popover-up? ctx) (declined? ctx tag-name))))

(defn on-input!
  "After the input value changed (not while composing): typing `#` or ⌫ into
   a token opens the popover; leaving the token closes it. Paste, undo and
   other edits never open it."
  [ctx ^js e]
  (when-let [el (input-el ctx)]
    (let [native (some-> e .-nativeEvent)
          input-type (some-> native .-inputType)
          data (some-> native .-data)
          token (token-at-caret el)]
      (reset! (:*caret ctx) (.-selectionStart el))
      (forget-declined! ctx (.-value el))
      ;; the first tag typed or pasted reads the tag list; a pasted one may
      ;; have been made since it was read
      (when (or (nil? @(:*catalog ctx)) (= input-type "insertFromPaste"))
        (sync-catalog! ctx (.-value el)))
      (when (and (enabled? ctx) (seq (tag-tokens/parse (.-value el))))
        (load-names-soon! ctx))
      (cond
        @(:*open? ctx)
        (if token (reset! (:*idx ctx) 0) (close! ctx))

        (and token
             (or (and (= input-type "insertText") (= data "#"))
                 (contains? reopen-input-types input-type)))
        (open! ctx)))))

(defn- on-before-input!
  "`#[[` closes itself with the caret between the brackets, `]` steps over
   the closing ones, and ⌫ in an empty `#[[]]` takes back the `[` (see
   `tag-tokens/bracket-edit`). Written as typing is, so ⌘Z undoes it."
  [ctx ^js e]
  (when-let [^js el (input-el ctx)]
    (let [caret (.-selectionStart el)]
      (when (and (enabled? ctx)
                 (not (.-isComposing e))
                 (= caret (.-selectionEnd el)))
        (when-let [{splice :replace caret' :caret}
                   (tag-tokens/bracket-edit (.-value el) caret (.-inputType e) (.-data e))]
          (.preventDefault e)
          (when-let [[from to text] splice]
            (let [value (.-value el)
                  value' (str (subs value 0 from) text (subs value to))]
              (.setSelectionRange el from to)
              (when-not (and (if (= "" text)
                               (js/document.execCommand "delete" false)
                               (js/document.execCommand "insertText" false text))
                             (= value' (.-value el)))
                ((:set-input! ctx) value'))))
          (set-caret! ctx caret'))))))

(defn on-composition-start!
  [ctx]
  (reset! (:*composing? ctx) true))

(defn on-composition-end!
  "An IME committed `data`. Some (Rime, some Pinyin layouts) send `#` this
   way, alone or with what follows, so a commit that typed the token's `#`
   opens the popover as typing it would."
  [ctx data]
  (reset! (:*composing? ctx) false)
  (when-let [el (input-el ctx)]
    (let [caret (.-selectionStart el)
          token (token-at-caret el)]
      (reset! (:*caret ctx) caret)
      (when (and (enabled? ctx) (seq (tag-tokens/parse (.-value el))))
        (load-names-soon! ctx))
      (cond
        (nil? token)
        (close! ctx)

        ;; the rows changed under the highlight, as on-input! has it
        @(:*open? ctx)
        (reset! (:*idx ctx) 0)

        (and (string? data)
             (string/includes? data "#")
             (>= (:start token) (- caret (count data))))
        (open! ctx)))))

(defn- on-selection-change!
  "The caret moved (arrows, Home/End, clicks): follow it, and close the
   popover once it leaves the token. Moving never opens it."
  [ctx]
  (when-let [el (input-el ctx)]
    (when (= el (.-activeElement js/document))
      (let [caret (.-selectionStart el)]
        (when (not= caret @(:*caret ctx))
          (reset! (:*caret ctx) caret)
          (when (and @(:*open? ctx) (not (token-at-caret el)))
            (close! ctx)))))))

(def ^:private pill-hit-slop
  "How far (px) past a pill's text a click still counts as on it."
  2)

(defn- layer-el
  [ctx]
  (some-> (input-el ctx) .-parentNode (.querySelector ".cp__cmdk-tag-layer")))

(defn- token-el-at-point
  [^js layer x y]
  (some (fn [^js el]
          (let [r (.getBoundingClientRect el)]
            (when (and (<= (- (.-left r) pill-hit-slop) x (+ (.-right r) pill-hit-slop))
                       (<= (.-top r) y (.-bottom r)))
              el)))
        (some-> layer (.querySelectorAll "[data-token-start]") array-seq)))

(defn on-click!
  "A click inside a token reopens it for editing; elsewhere closes."
  [ctx ^js e]
  (when-let [el (input-el ctx)]
    (reset! (:*caret ctx) (.-selectionStart el))
    (if (and (= (.-selectionStart el) (.-selectionEnd el))
             (token-el-at-point (layer-el ctx) (.-clientX e) (.-clientY e))
             (token-at-caret el))
      (open! ctx)
      (close! ctx))))

(defn on-blur!
  "Focus left the input: close, unless it went into the picker (its clicks
   pick), or to another window."
  [ctx ^js e]
  (let [^js next-el (.-relatedTarget e)]
    (when (and @(:*open? ctx)
               (.hasFocus js/document)
               (not (some-> next-el (.closest "[data-cmdk-tag-picker]"))))
      (close! ctx))))

(declare token-rect)

(defn- reveal-caret!
  "Scroll the input so `x`, where its caret now is on screen, shows with a
   little room past it. A caret set from script stays where Chrome had the
   text, which after stepping over a long pill can be past the edge."
  [ctx x]
  (when-let [^js el (input-el ctx)]
    (let [r (.getBoundingClientRect el)
          cs (js/getComputedStyle el)
          px #(js/parseFloat (gobj/get cs %))
          left (+ (.-left r) (px "borderLeftWidth") (px "paddingLeft"))
          right (- (.-right r) (px "borderRightWidth") (px "paddingRight"))
          room (min 24 (/ (- right left) 4))]
      (cond
        (> x (- right room))
        (set! (.-scrollLeft el) (+ (.-scrollLeft el) (- x (- right room))))

        (< x (+ left room))
        (set! (.-scrollLeft el) (- (.-scrollLeft el) (- (+ left room) x)))))))

(defn- skip-token!
  "←/→ step over a whole closed token, so a pill moves like one character."
  [ctx ^js e dir]
  (let [el (input-el ctx)
        start (.-selectionStart el)]
    (when (and (= start (.-selectionEnd el))
               (not (.-shiftKey e)) (not (.-altKey e)) (not (.-metaKey e)) (not (.-ctrlKey e)))
      (when-let [token (some (fn [token]
                               (when (and (tag-tokens/tag-token? token)
                                          ;; an unclosed `#[[Fall 20` is still being typed
                                          (:closed? token)
                                          (if (= dir :right)
                                            (= start (:start token))
                                            (= start (:end token))))
                                 token))
                             (tag-tokens/parse (.-value el)))]
        (util/stop e)
        (set-caret! ctx (if (= dir :right) (:end token) (:start token)))
        (when-let [^js r (token-rect ctx (:start token))]
          (reveal-caret! ctx (if (= dir :right) (.-right r) (.-left r))))
        true))))

(defn- option-id
  [ctx idx]
  (str (:listbox-id ctx) "-" idx))

(defn- scroll-chosen-into-view!
  [ctx idx]
  (some-> (js/document.getElementById (option-id ctx idx))
          (.scrollIntoView #js {:block "nearest"})))

(defn- preview-showing?
  "Whether the pill shows the chosen tag's grey completion, the model's
   `:ghost` its overlay draws (an existing tag, more of it than typed; the
   caret at the end of the input, or in `#[[fall|]]` before the closing
   brackets it already has), the caret where the model has it and nothing
   selected. ⇥ and → take exactly that."
  [ctx {:keys [ghost caret]}]
  (let [^js el (input-el ctx)]
    (boolean
     (and ghost el
          (= caret (.-selectionStart el) (.-selectionEnd el))))))

(defn- rtl?
  [^js el]
  (= "rtl" (.-direction (js/getComputedStyle el))))

(defn- picker-on-screen?
  "Whether the picker is still to be seen once closed: its popover not yet
   gone (it leaves in a later commit than the close), or its copy fading
   out where it was (see `fade-out-exit!`)."
  [ctx]
  (boolean
   (or @(:*exiting ctx)
       (some-> (input-el ctx) .-ownerDocument (.getElementById (:listbox-id ctx))))))

(defn- enter!
  "↵, with any modifier, while the picker is to be seen in any state: up
   (rows, or a built-in tag's message alone), still coming up, or going
   (its popover not yet gone, its copy fading out); and a ↵ held on from
   one it took. It's never the Omnibox's in the same keystroke: a chosen
   row is ↵'s (a tag is added, New tag or Convert makes one), and with
   none ↵ keeps the text as typed, as Esc does. Either way the picker
   closes, the Omnibox's ↵ button comes back, and the next ↵ is the
   Omnibox's. With nothing of the picker on screen (a `#` with no name
   yet, a name with nothing to list) ↵ is the Omnibox's, as its button
   says. An IME's ↵ never gets here (see `keydown!`). Returns whether it
   took `e`."
  [ctx ^js e {:keys [active chosen popover?]}]
  (let [*held (:*enter-held? ctx)]
    (cond
      chosen
      (do (util/stop e) (reset! *held true) (choose! ctx chosen) true)

      (or popover? (picker-on-screen? ctx) (and (.-repeat e) @*held))
      (do (util/stop e) (reset! *held true) (keep-as-text! ctx) true)

      :else
      (do (reset! *held false)
          (when active (close! ctx))
          false))))

(defn keydown!
  "Keys the tag picker owns. Returns true when it handled `e`; the Omnibox
   then leaves the key alone. While the picker shows, ↑↓ move its
   highlight, ↵ (⇧↵ and ⌘↵ alike) picks the chosen row or, with none,
   keeps the text as Esc does: never the Omnibox's in the same keystroke
   (see `enter!`). ⇥ and → take the tag its grey completion shows, as ↵
   does (→ only once, held or not, and not right to left); with no
   completion showing they are the browser's (→ moves the caret, ⇥ the
   focus). ⇥ also swaps a \"Did you mean\" suggestion from in or right
   after the misspelt tag. ←/→ step over pills. While an IME composes,
   every key is its own (↵ commits the composition)."
  [ctx ^js e]
  (let [k (.-key e)
        ctrl? (.-ctrlKey e)
        plain? (not (or (.-shiftKey e) (.-altKey e) (.-metaKey e) ctrl?))
        {:keys [composing? active rows idx chosen typo-at-caret?] :as m} (model ctx)]
    (cond
      (or composing? (util/native-event-is-composing? e) (not (enabled? ctx)))
      false

      ;; One list owns the arrows: the picker's while it shows (⌘↑↓ stay
      ;; the Omnibox's show more / show less).
      (and active
           (or (and (or (= k "ArrowDown") (= k "ArrowUp"))
                    (not (util/meta-key? e)))
               (and ctrl? (or (= k "n") (= k "p")))))
      (do
        (util/stop e)
        (when (seq rows)
          (let [next-idx (mod (+ idx (if (or (= k "ArrowDown") (= k "n")) 1 -1)) (count rows))]
            (reset! (:*idx ctx) next-idx)
            (scroll-chosen-into-view! ctx next-idx)))
        true)

      ;; ↵ while the picker is to be seen is its own, in any state and
      ;; with any modifier (⇧↵ and ⌘↵ open in the sidebar once it's gone).
      (= k "Enter")
      (enter! ctx e m)

      ;; Inline completion, as in an address bar: ⇥ and → take the tag the
      ;; grey completion shows (so an existing one, with nothing after the
      ;; tag and nothing selected), as ↵ does, and typing goes on past its
      ;; pill. New tag and Convert make a tag, so they stay on
      ;; ↵. A held → doesn't take it, nor → in a right-to-left input.
      (and active plain? (preview-showing? ctx m)
           (or (= k "Tab")
               (and (= k "ArrowRight") (not (.-repeat e)) (not (rtl? (input-el ctx))))))
      (do (util/stop e) (choose! ctx chosen) true)

      (and (= k "Tab") plain? (not active) typo-at-caret?)
      (do (util/stop e) (swap-typo! ctx))

      ;; Anywhere else (no completion showing: New tag, Convert, the caret
      ;; back in the text, a selection, a modifier) → and ⇥ are the
      ;; browser's: → moves the caret, ⇥ the focus, which leaves the input,
      ;; so the picker closes.
      (and (= k "Tab") active)
      (do (close! ctx) false)

      ;; The popover normally takes Esc itself (Radix, before this runs);
      ;; this covers an Esc that reaches us while it is still opening.
      (and (= k "Escape") @(:*open? ctx) (not (shui/popup-escape-handled? e)))
      (do (util/stop e) (keep-as-text! ctx) true)

      (and (not active) (= k "ArrowRight"))
      (boolean (skip-token! ctx e :right))

      (and (not active) (= k "ArrowLeft"))
      (boolean (skip-token! ctx e :left))

      :else false)))

;; Rendering: colour layer ----------------------------------------------------

(def ^:private layer-bleed
  "How far (px) the layer reaches past the input's text box, so a pill's fill
   isn't cut where no text is clipped."
  4)

(def ^:private copied-styles
  ["fontFamily" "fontSize" "fontWeight" "fontStyle" "fontStretch" "fontVariant"
   "fontFeatureSettings" "fontVariationSettings" "fontKerning" "fontOpticalSizing"
   "letterSpacing" "wordSpacing" "textIndent" "textTransform" "textRendering"
   "lineHeight" "paddingTop" "paddingBottom" "direction" "tabSize"])

(defn- same-token?
  "Whether `token` is `active` (which may carry a `:reach`)."
  [token active]
  (= (:start token) (:start active)))

(defn- token-class
  [token active]
  (cond
    (same-token? token active) "is-typing"
    (not (tag-tokens/tag-token? token)) nil
    (existing-tag? (:name token)) "is-tag"
    :else "is-new"))

(defn tag-chip
  "A tag drawn as a pill: `#` dimmed (full in `#[[…]]`, whose brackets are
   dimmed instead). `text` is the token's text as typed, or a tag's name for
   create rows. `slot` goes right after the name, before any `]]`."
  ([text token] (tag-chip text token nil))
  ([text {:keys [bracket? closed?]} slot]
   (if bracket?
     (let [inner-end (if closed? (- (count text) 2) (count text))]
       [:<>
        "#"
        [:span.cp__cmdk-tag-bracket "[["]
        (subs text 3 inner-end)
        slot
        (when closed? [:span.cp__cmdk-tag-bracket "]]"])])
     [:<>
      [:span.cp__cmdk-tag-hash "#"]
      (subs text 1)
      slot])))

(defn- token-node
  "A token's pill. With a `slot` (the placeholder, or the ghost of the tag
   it completes to) its text stays, unseen, where the input has it, and the
   pill is drawn again over it with the slot after the name: out of the text
   flow, so no glyph after it moves off the input's own caret and clicks."
  [text token cls slot]
  [:span.cp__cmdk-tag {:key (str "t" (:start token))
                       :class (cond-> cls slot (str " has-slot"))
                       :data-token-start (:start token)}
   (if slot
     [:<>
      [:span.cp__cmdk-tag-typed (tag-chip text token)]
      [:span.cp__cmdk-tag.cp__cmdk-tag-slot-pill {:class cls}
       [:span.cp__cmdk-tag-slot-text (tag-chip text token slot)]]]
     (tag-chip text token))])

(defn- layer-nodes
  [{:keys [value tokens active ghost hint?]}]
  (loop [pos 0 [token & more] tokens acc []]
    (if token
      (let [cls (token-class token active)
            active? (same-token? token active)
            ;; `#Node.`: the `.` typed past the tag
            end (max (:end token) (or (when active? (:reach active)) 0))
            ;; the name's slot: the placeholder while there is none, or the
            ;; ghost going on from what was typed, `.`s past the tag too
            slot (when active?
                   (cond
                     hint? [:span.cp__cmdk-tag-hint (t :cmdk.tag-picker/placeholder)]
                     ghost [:span.cp__cmdk-tag-ghost ghost]))
            pill-end (if slot end (:end token))
            acc (cond-> acc
                  (< pos (:start token)) (conj [:span {:key (str "p" pos)} (subs value pos (:start token))]))
            acc (if cls
                  (conj acc (token-node (subs value (:start token) pill-end) token cls slot))
                  (conj acc [:span {:key (str "p" (:start token))} (subs value (:start token) (:end token))]))
            acc (cond-> acc
                  (< pill-end end) (conj [:span {:key (str "p" (:end token))} (subs value (:end token) end)]))]
        (recur end more acc))
      (cond-> acc
        (< pos (count value)) (conj [:span {:key (str "p" pos)} (subs value pos)])))))

(defn- layer-active?
  "Whether the layer draws the text (so the input's own text is hidden)."
  [ctx {:keys [composing? tokens active]}]
  (and (enabled? ctx)
       (not composing?)
       (some #(or (tag-tokens/tag-token? %) (same-token? % active)) tokens)))

(declare reposition-popover!)

(hsx/defc tag-layer
  "The colour layer: the input's text again, with `#tag` tokens drawn as
   pills. It sits behind the transparent input, copies its font metrics and
   follows its horizontal scroll, so glyphs and caret line up."
  [ctx]
  (let [[_input] (hooks/use-atom (:*input ctx))
        [_caret] (hooks/use-atom (:*caret ctx))
        [_open?] (hooks/use-atom (:*open? ctx))
        [_composing?] (hooks/use-atom (:*composing? ctx))
        [_idx] (hooks/use-atom (:*idx ctx))
        [_catalog] (hooks/use-atom (:*catalog ctx))
        [_loaded] (hooks/use-atom (:*loaded ctx))
        *layer (hooks/use-ref nil)
        *text (hooks/use-ref nil)
        m (model ctx)
        active? (layer-active? ctx m)
        sync! (fn []
                (when-let [^js el (input-el ctx)]
                  (when-let [^js text (hooks/deref *text)]
                    (let [scroll-left (.-scrollLeft el)
                          max-scroll (- (.-scrollWidth el) (.-clientWidth el))]
                      (set! (.. text -style -transform)
                            (str "translateX(" (- scroll-left) "px)"))
                      ;; Clip where the input clips (its content box) on a side
                      ;; text runs past; elsewhere let a pill's fill bleed.
                      (when-let [^js layer (hooks/deref *layer)]
                        (set! (.. layer -style -clipPath)
                              (str "inset(0 " (if (< scroll-left (dec max-scroll)) layer-bleed 0) "px 0 "
                                   (if (pos? scroll-left) layer-bleed 0) "px)")))
                      (reposition-popover! ctx)))))
        copy-metrics! (fn []
                        (when-let [^js el (input-el ctx)]
                          (when-let [^js layer (hooks/deref *layer)]
                            (let [cs (js/getComputedStyle el)
                                  px #(js/parseFloat (gobj/get cs %))
                                  style (.-style layer)]
                              (doseq [k copied-styles]
                                (gobj/set style k (gobj/get cs k)))
                              (set! (.-left style) (str (- (+ (px "paddingLeft") (px "borderLeftWidth")) layer-bleed) "px"))
                              (set! (.-right style) (str (- (+ (px "paddingRight") (px "borderRightWidth")) layer-bleed) "px"))
                              (set! (.-paddingLeft style) (str layer-bleed "px"))
                              (set! (.-paddingTop style) (str (+ (px "paddingTop") (px "borderTopWidth")) "px"))))))
        turn-on! (fn []
                   (when-let [^js el (input-el ctx)]
                     (when active? (copy-metrics!))
                     (.toggle (.-classList el) "has-tag-layer" (boolean active?))))]
    ;; Copy the input's font metrics and padding onto the layer when it turns
    ;; on (and on resize, below), and hide the input's own glyphs only while
    ;; the layer draws them (its caret keeps the text colour).
    (hooks/use-layout-effect!
     (fn [] (turn-on!) js/undefined)
     [active?])
    ;; Every render: the text changed, so may the input's scroll.
    (hooks/use-layout-effect!
     (fn [] (when active? (sync!)) js/undefined))
    (hooks/use-effect!
     (fn []
       ;; On mount the layer's layout effect runs before the input (its later
       ;; sibling) has its ref, so a reopened Omnibox with a #tag query
       ;; turns the layer on here.
       (turn-on!)
       (when active? (sync!))
       (when-let [^js el (input-el ctx)]
         (let [on-scroll (fn [] (sync!))
               on-sel (fn []
                        (when (= el (.-activeElement js/document))
                          (on-selection-change! ctx)
                          (js/requestAnimationFrame sync!)))
               on-before-input (fn [e] (on-before-input! ctx e))
               on-resize (fn [] (copy-metrics!) (sync!))
               ;; the input's own size (the dialog animates its width), as
               ;; well as the window's
               observer (js/ResizeObserver. on-resize)]
           (.addEventListener el "scroll" on-scroll)
           (.addEventListener el "beforeinput" on-before-input)
           (.addEventListener js/document "selectionchange" on-sel)
           (.addEventListener js/window "resize" on-resize)
           (.observe observer el)
           #(do (.removeEventListener el "scroll" on-scroll)
                (.removeEventListener el "beforeinput" on-before-input)
                (.removeEventListener js/document "selectionchange" on-sel)
                (.removeEventListener js/window "resize" on-resize)
                (.disconnect observer)))))
     [])
    [:div.cp__cmdk-tag-layer {:ref *layer
                              :aria-hidden true
                              :class (when active? "is-active")}
     [:div.cp__cmdk-tag-layer-text {:ref *text}
      (when active? (layer-nodes m))]]))

;; Rendering: popover ---------------------------------------------------------

(def ^:private picker-inset
  "Gap (px) the picker keeps from the Omnibox's sides."
  12)

(def ^:private picker-nudge
  "How far (px) left of its tag's `#` the picker starts, so the rows' icons
   line up under it."
  6)

(def ^:private picker-width
  "Room for its rows' names and counts, and for its footer's keys on one
   line."
  344)

(def ^:private narrow-width
  "Under this Omnibox width the picker spans it."
  480)

(def ^:private pill-ring
  "How far (px) a pill's fill or dashed outline reaches past its box (its
   2px ring in cmdk.css)."
  2)

(defn- token-rect
  [ctx start]
  (some-> (layer-el ctx)
          (.querySelector (str "[data-token-start='" start "']"))
          .getBoundingClientRect))

(defn- placement
  "Where the picker hangs, from its tag's box `r`: off the pill itself, at
   shui's usual side offset from its ring (as the editor's caret popups
   hang), starting at the tag (kept inside the Omnibox), or across the
   Omnibox when it is narrow. Anchored to the whole pill, so a flip puts it
   above the pill. {:anchor [x y w h] :width px-or-nil}."
  [ctx ^js r]
  (let [^js el (input-el ctx)
        ;; the dialog's edges, or the sidebar search's
        ^js box (some-> (or (.closest el ".ls-dialog-cmdk") (.closest el ".cp__cmdk"))
                        .getBoundingClientRect)]
    (when box
      (let [narrow? (< (.-width box) narrow-width)
            x (if narrow?
                (+ (.-left box) picker-inset)
                (-> (- (.-left r) picker-nudge)
                    (min (- (.-right box) picker-inset picker-width))
                    (max (+ (.-left box) picker-inset))))]
        {:anchor [x (- (.-top r) pill-ring) 1 (+ (.-height r) (* 2 pill-ring))]
         :width (when narrow? (- (.-width box) (* 2 picker-inset)))}))))

(defn- mark-placed!
  "Marks the Omnibox while the popover is on screen, which cmdk.css dims it
   behind by: from Radix placing it, in the commit that drops the
   `animation: none` it holds inline until then (so its fade-in and the dim
   start together), to the commit that takes it out. A mark, not a
   `body:has()` on the popover's inline style: that made every inline-style
   write on the page restyle the whole document."
  [ctx placed?]
  (some-> (input-el ctx)
          (.closest ".cp__cmdk")
          (.toggleAttribute "data-cmdk-tag-picker-placed" placed?)))

(defn- content-props
  [ctx width]
  {:data-cmdk-tag-picker true
   ;; the listbox inside speaks for it; focus stays in the input
   :role "presentation"
   :style (when width {:width width})
   :onPlaced #(mark-placed! ctx true)
   :onOpenAutoFocus #(.preventDefault %)
   :onCloseAutoFocus #(.preventDefault %)
   ;; Esc keeps the token as text, and turns down its Convert row
   :onEscapeKeyDown (fn [_] (decline! ctx) nil)
   ;; its anchor moves as the input scrolls
   :update-position-strategy "always"
   ;; Clicks in the input are its own business (a click inside a token
   ;; keeps it open).
   :onPointerDownOutside (fn [^js e]
                           (not= (.-target e) (input-el ctx)))})

(defn- reposition-popover!
  "The input scrolled or resized: move an open popover with its token."
  [ctx]
  (when (and @(:*open? ctx) (input-el ctx))
    (when-let [[_ config] (shui-popup/get-popup (:popup-id ctx))]
      (when-let [{:keys [anchor width]} (some->> (model ctx) :active :start (token-rect ctx) (placement ctx))]
        (when (not= anchor (:position config))
          (shui-popup/update-popup! (:popup-id ctx) :position anchor))
        ;; just the width: the rest (its alignment) was set when it opened
        (when (not= width (get-in config [:content-props :style :width]))
          (shui-popup/update-popup! (:popup-id ctx) [:content-props :style] (when width {:width width})))))))

(defn- item-renderer-config
  "The shared combobox row, configured like `select`'s: the tag's icon in
   front, and the :create tile for \"New tag:\"."
  []
  {:icon-fn (fn [row]
              (cond
                (:new-tag? row) "plus"
                (:convert-page-to-tag? row) "file"
                :else (let [icon (:icon row)]
                        (cond
                          (string? icon) icon
                          (= :tabler-icon (:type icon)) (:id icon)
                          ;; emoji/text/avatar icons draw through :rich-icon-fn
                          :else nil))))
   :rich-icon-fn (fn [row]
                   (let [icon (:icon row)]
                     (when (and (map? icon) (not= :tabler-icon (:type icon)))
                       icon)))
   :icon-variant-fn (fn [row] (if (:new-tag? row) :create :default))
   :new-item-patterns [(new-tag-prefix)]
   :text-fn (fn [row] (or (:friendly-title row) (:label row) (:block/title row)))
   :on-pointer-down util/stop-propagation
   :gap-size 3})

(defn- row-label
  [row idx total]
  (if (tag-row? row)
    (t :cmdk.tag-picker/option-label (:block/title row) (or (:page-count row) 0) (inc idx) total)
    (or (:friendly-title row) (:label row))))

(defn- row-render
  "The shared combobox row, plus the tag's page count on the right."
  [config row chosen?]
  [:div.cp__cmdk-tag-picker-row {:aria-hidden true}
   [:div.flex-1.min-w-0 (item-renderer/render-item row chosen? config)]
   (when-let [n (:page-count row)]
     [:span.cp__cmdk-tag-picker-count n])])

(defn- key-hints
  "The keys the picker answers to now, as [template keycap] pairs, so no
   key does what this doesn't say: ↑↓ with rows to move through; for a
   chosen tag ↵ adds it (typed out in full too), and ⇥ too while its grey
   completion shows (so not then: there's nothing left to complete); for
   New tag or Convert only ↵, which makes the tag; and Esc, which closes it
   and keeps the token as typed, as ↵ does with no row chosen (a built-in
   tag's message). (→ is ⇥'s twin, unsaid.)"
  [{:keys [rows chosen ghost]}]
  (cond-> []
    (< 1 (count rows))
    (conj [(t :cmdk.tag-picker/key-choose) (shui/shortcut ["up" "down"])])

    (and chosen (tag-row? chosen))
    (conj [(t :cmdk.tag-picker/key-add) (shui/shortcut (if ghost ["return" "tab"] "return"))])

    (:new-tag? chosen)
    (conj [(t :cmdk.tag-picker/key-create) (shui/shortcut "return")])

    (:convert-page-to-tag? chosen)
    (conj [(t :cmdk.tag-picker/key-convert) (shui/shortcut "return")])

    true
    (conj [(t :cmdk.tag-picker/key-keep) (shui/shortcut (if chosen "esc" ["return" "esc"]))])))

(defn- picker-footer
  "One line under the rows saying what the keys do, in the editor's `#`
   popup's hint style."
  [m]
  [:div.cp__cmdk-tag-picker-footer
   (apply combobox/key-hint
          (interpose [:span.cp__cmdk-tag-picker-footer-dot "·"]
                     (for [[template keycap] (key-hints m)]
                       [:span.cp__cmdk-tag-picker-key
                        (i18n/interpolate-rich-text-node template [keycap])])))])

(defn- reduced-motion?
  []
  (.-matches (js/window.matchMedia "(prefers-reduced-motion: reduce)")))

(defn- stash-exit!
  "The popover is about to hide: keep a copy of it to fade out where it was
   once it's gone. Only a look: inert and aria-hidden, without any id (the
   picker's listbox and rows, which the input names, and the shared
   combobox's, so no id is ever twice on the page; cmdk.css styles the copy
   by its own attribute) or data-cmdk-tag-picker (so nothing takes it for
   the picker, and the list comes back as it goes), fixed over the same
   box. None with reduced motion, or before it's placed."
  [ctx]
  (when-let [^js el (some-> (js/document.getElementById (:listbox-id ctx))
                            (.closest "[data-cmdk-tag-picker]"))]
    (when-not (or (reduced-motion?)
                  (string/includes? (or (.getAttribute el "style") "") "animation:"))
      (let [rect (.getBoundingClientRect el)
            z (some-> (.closest el "[data-radix-popper-content-wrapper]") js/getComputedStyle .-zIndex)
            ^js copy (.cloneNode el true)]
        (.removeAttribute copy "id")
        (.forEach (.querySelectorAll copy "[id]") #(.removeAttribute ^js % "id"))
        (doto copy
          (.removeAttribute "data-cmdk-tag-picker")
          (.removeAttribute "data-state")
          (.setAttribute "data-cmdk-tag-picker-exit" "")
          (.setAttribute "aria-hidden" "true")
          (.setAttribute "inert" ""))
        (js/Object.assign (.-style copy)
                          #js {:position "fixed"
                               :left (str (.-left rect) "px")
                               :top (str (.-top rect) "px")
                               :width (str (.-width rect) "px")
                               :height (str (.-height rect) "px")
                               :margin "0"
                               :zIndex (if (seq z) z "50")
                               :pointerEvents "none"})
        (reset! (:*exit ctx) copy)))))

(defn- drop-exiting!
  [ctx]
  (some-> @(:*exiting ctx) .remove)
  (reset! (:*exiting ctx) nil))

(defn- fade-out-exit!
  "The popover is going: React takes it out in this commit, before the frame
   is painted. Its copy takes its place there and fades out (cmdk.css), in
   the frame the list starts coming back."
  [ctx]
  (when-let [^js copy @(:*exit ctx)]
    (reset! (:*exit ctx) nil)
    (drop-exiting! ctx)
    (reset! (:*exiting ctx) copy)
    (.appendChild js/document.body copy)
    ;; gone when its fade is done (or at once, with none: reduced motion)
    (let [done! #(do (.remove copy)
                     (when (identical? copy @(:*exiting ctx))
                       (reset! (:*exiting ctx) nil)))]
      (-> (js/Promise.all (.map (.getAnimations copy) #(.-finished ^js %)))
          (.then done! done!)))))

(hsx/defc picker-content
  [ctx]
  (let [[_input] (hooks/use-atom (:*input ctx))
        [_caret] (hooks/use-atom (:*caret ctx))
        [_idx] (hooks/use-atom (:*idx ctx))
        [_catalog] (hooks/use-atom (:*catalog ctx))
        [_loaded] (hooks/use-atom (:*loaded ctx))
        {:keys [active popover?] :as m} (model ctx)
        ;; Closing (a pick, ⌫ back to a lone #), it keeps what it showed
        ;; until it's gone: its last rows, not an empty box for a frame,
        ;; and those are what fade out.
        ^js shown (hooks/use-ref nil)
        _ (when popover? (set! (.-current shown) m))
        {:keys [rows reserved] :as m'} (if popover? m (or (.-current shown) m))
        config (item-renderer-config)
        total (count rows)]
    ;; how the Omnibox recedes: set while picking, left as it was through
    ;; the close, gone with the popover
    (hooks/use-layout-effect!
     (fn []
       (when active
         (reset! (:*recede ctx) true))))
    (hooks/use-layout-effect!
     (fn []
       ;; a copy still fading out where it was goes as this comes in
       (drop-exiting! ctx)
       ;; unmarked last, as React takes the popover out right after this
       ;; (its copy's fade-out starts with the list still dimmed)
       #(do (reset! (:*recede ctx) false)
            (fade-out-exit! ctx)
            (mark-placed! ctx false)))
     [])
    [:<>
     [:div {:role "listbox"
            :id (:listbox-id ctx)
            :aria-label (t :cmdk.tag-picker/label)}
      (combobox/combobox
       rows
       {:show-search-input? false
        :*current-idx (:*idx ctx)
        :id-prefix (:listbox-id ctx)
        :item-props-fn (fn [row idx chosen?]
                         {:role "option"
                          :tab-index "-1"
                          :aria-selected chosen?
                          :aria-label (row-label row idx total)})
        :on-chosen (fn [row _e] (choose! ctx row))
        :item-render (fn [row chosen?] (row-render config row chosen?))
        ;; without rows the popover hangs only for a built-in tag (see :popover?)
        :empty-placeholder (when reserved
                             [:div.cp__cmdk-tag-picker-empty
                              (t :class.validation/cant-set-tag-built-in (:block/title reserved))])})]
     ;; the keys, a built-in's message too: ↵ there keeps the text, as Esc
     (when (or (seq rows) reserved)
       (picker-footer m'))]))

(defn- set-input-aria!
  "While the popover is up the input is the picker's combobox: it controls
   the picker's list and names the chosen option (focus never leaves the
   input). Otherwise it is the Omnibox's results list's."
  [ctx show? idx]
  (reset! (:*aria ctx)
          (when show?
            {:expanded? true
             :controls (:listbox-id ctx)
             :active-descendant (when (some? idx) (option-id ctx idx))})))

(hsx/defc tag-picker
  "Opens the shared combobox under the input for the token being edited
   once it has something to list, and announces the hint of a `#` with no
   name yet, a \"Did you mean\" suggestion, or the tag a pick added."
  [ctx]
  (let [[_open?] (hooks/use-atom (:*open? ctx))
        [_composing?] (hooks/use-atom (:*composing? ctx))
        [_input] (hooks/use-atom (:*input ctx))
        [_caret] (hooks/use-atom (:*caret ctx))
        [_idx] (hooks/use-atom (:*idx ctx))
        [_catalog] (hooks/use-atom (:*catalog ctx))
        [_loaded] (hooks/use-atom (:*loaded ctx))
        [announcement] (hooks/use-atom (:*announcement ctx))
        {:keys [active rows idx popover? hint? typo typo-at-caret?]} (model ctx)
        start (:start active)
        ;; `active` is the token being picked: open, not composing
        show? popover?
        popup-id (:popup-id ctx)]
    ;; A layout effect: a popover left with nothing to list (⌫ back to a
    ;; lone `#`) goes before the frame that drew the hint is painted,
    ;; rather than hang over the results one frame longer.
    (hooks/use-layout-effect!
     (fn []
       (if show?
         (let [show! (fn []
                       (when-let [{:keys [anchor width]}
                                  (and (:popover? (model ctx))
                                       (some->> (token-rect ctx start) (placement ctx)))]
                         (shui/popup-show!
                          anchor
                          (fn [_] (picker-content ctx))
                          {:id popup-id
                           :align :start
                           :target (input-el ctx)
                           :force-popover? true
                           ;; As it hides, however, a copy of it fades out
                           ;; where it was.
                           :on-before-hide (fn [_e] (stash-exit! ctx) nil)
                           ;; Dismissed (Esc, a click outside), the picker
                           ;; closes. Hidden with nothing to list (⌫ back to
                           ;; a lone `#`) or for an IME composition, it stays
                           ;; open: the popover comes back with rows.
                           :on-after-hide #(when (:popover? (model ctx))
                                             (reset! (:*open? ctx) false))
                           :content-props (content-props ctx width)})))
               ;; After the layer has drawn the token. A close before then (Esc
               ;; right after #) cancels it, or the popover would open orphaned.
               frame (js/requestAnimationFrame show!)]
           #(js/cancelAnimationFrame frame))
         (do (shui/popup-hide! popup-id) js/undefined)))
     [show? start])
    ;; A layout effect: the input changes hands in the commit the popover
    ;; comes or goes, not a frame later.
    (hooks/use-layout-effect!
     (fn [] (set-input-aria! ctx show? (when (seq rows) idx)) js/undefined)
     [show? idx (count rows)])
    (hooks/use-effect!
     (fn [] #(do (shui/popup-hide! popup-id)
                 (some-> @(:*load-timer ctx) js/clearTimeout)))
     [])
    [:span.sr-only {:role "status"}
     (cond
       ;; the hint the layer draws after the `#` (aria-hidden there)
       hint?
       (t :editor/search-for-tag)

       (and typo typo-at-caret?)
       (t :cmdk.create/did-you-mean (tag-tokens/tag-text (:block/title (:tag typo))))

       :else
       announcement)]))

;; Footer ---------------------------------------------------------------------

(defn footer
  "The Omnibox's footer tip while a typo row shows, or nil to keep its own.
   (The picker's keys show in the picker.) `:tip` is `[template args]` for
   the Omnibox's tip line."
  [ctx]
  (let [{:keys [active typo typo-at-caret?]} (model ctx)]
    (when (and (not active) typo typo-at-caret?)
      {:tip [(t :cmdk.tip/switch-tag) [(shui/shortcut "⇥")
                                       (tag-tokens/tag-text (:block/title (:tag typo)))]]})))
