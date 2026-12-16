(ns frontend.components.cmdk.tag-pill
  "Omnibox `#tag` pills. The input stays a plain native input; a colour layer
   behind it redraws the text with `#tag` tokens in Logseq's tag style, and
   the editor's # popover opens at the token to pick a tag.

   Everything here works off a context map from `init-ctx`, so the Omnibox
   owns the input and its keys and this namespace only reads and rewrites it."
  (:require [clojure.string :as string]
            [frontend.components.cmdk.tag-tokens :as tag-tokens]
            [frontend.components.combobox :as combobox]
            [frontend.components.combobox.item-renderer :as item-renderer]
            [frontend.components.icon :as icon-component]
            [frontend.context.i18n :refer [t]]
            [frontend.db :as db]
            [frontend.db.async :as db-async]
            [frontend.db.model :as db-model]
            [frontend.handler.db-based.page :as db-page-handler]
            [frontend.handler.search :as search-handler]
            [frontend.state :as state]
            [frontend.util :as util]
            [logseq.db :as ldb]
            [logseq.shui.hooks :as hooks]
            [logseq.shui.popup.core :as shui-popup]
            [logseq.shui.ui :as shui]
            [promesa.core :as p]
            [io.factorhouse.hsx.core :as hsx]))

(def popup-id :cmdk-tag-picker)

(def ^:private max-rows 8)

(defn init-ctx
  "Tag pill state for one Omnibox. `input*` and `input-ref` are the Omnibox's
   own atoms; `set-input!` rewrites the input value (fn [value])."
  [{:keys [input* input-ref set-input!]}]
  {:input* input*
   :input-ref input-ref
   :set-input! set-input!
   :open?* (atom false)
   :composing?* (atom false)
   :caret* (atom 0)
   :idx* (atom 0)
   :catalog* (atom nil)
   ;; the db's max-tx when the catalogue was read
   :catalog-tx* (atom nil)
   :model-cache* (atom nil)})

;; Tag catalogue ---------------------------------------------------------------

(defn- same-tags?
  [a b]
  (and (= (count a) (count b))
       (every? true? (map #(and (= (:db/id %1) (:db/id %2))
                                (= (:block/title %1) (:block/title %2)))
                          a b))))

(defn- load-catalog-now!
  [{:keys [catalog* catalog-tx*]} repo]
  (let [tx @catalog-tx*
        old @catalog*
        titles (->> (db-model/get-all-classes repo {:except-root-class? true})
                    (map (fn [e] {:db/id (:db/id e)
                                  :block/uuid (:block/uuid e)
                                  :block/title (:block/title e)}))
                    (remove (comp string/blank? :block/title)))
        tags (if (same-tags? titles old)
               old
               ;; on a reload, keep the counts we had until the new ones arrive
               (let [known-counts (into {} (map (juxt :db/id :page-count)) old)]
                 (reset! catalog*
                         (mapv #(if-let [n (known-counts (:db/id %))] (assoc % :page-count n) %)
                               (tag-tokens/index-tags titles)))))]
    (p/let [counts (db-async/<q repo {:transact-db? false}
                                '[:find ?t (count ?b)
                                  :where
                                  [?t :block/tags :logseq.class/Tag]
                                  [?b :block/tags ?t]
                                  (not [?b :logseq.property/deleted-at])])]
      ;; only the latest read's counts (an older one may answer last)
      (when (= tx @catalog-tx*)
        (let [by-id (into {} counts)
              current @catalog*]
          (when (and (same-tags? current tags)
                     (not-every? #(= (:page-count %) (get by-id (:db/id %) 0)) current))
            (reset! catalog* (mapv #(assoc % :page-count (get by-id (:db/id %) 0)) current))))))))

(defn load-catalog!
  "Every tag, with how many nodes use it. Titles come from the main thread
   right away; the counts arrive from the worker. An unchanged list keeps
   the catalogue as it is, so what's indexed and cached from it stays.
   `:if-changed?` skips the read when the db hasn't changed since the last."
  [{:keys [catalog-tx*] :as ctx} & {:keys [if-changed?]}]
  (when-let [repo (state/get-current-repo)]
    (let [tx (:max-tx (db/get-db repo))]
      (when-not (and if-changed? (some? tx) (= tx @catalog-tx*))
        (reset! catalog-tx* tx)
        (load-catalog-now! ctx repo)))))

(defonce ^:private *by-name (atom nil))

(defn- tag-by-name
  "The catalog's tag called `tag-name`, ignoring case."
  [catalog tag-name]
  (let [[catalog' by-name] @*by-name
        by-name (if (identical? catalog catalog')
                  by-name
                  (let [m (into {} (map (juxt #(string/lower-case (:block/title %)) identity))
                                (reverse catalog))]
                    (reset! *by-name [catalog m])
                    m))]
    (get by-name (string/lower-case (string/trim (or tag-name ""))))))

(defn existing-tag
  [ctx tag-name]
  (tag-by-name @(:catalog* ctx) tag-name))

;; Model -----------------------------------------------------------------------

(defn- plain-page
  "A page (not a tag) titled `q`: the editor offers to convert it."
  [q]
  (let [page (db/get-page q)]
    (when (and page
               (not (ldb/class? page))
               ;; an alias of a tag already is that tag (as in the editor)
               (not (some ldb/class? (:block/_alias page)))
               (ldb/internal-page? page)
               (= (string/lower-case (:block/title page)) (string/lower-case q))
               (not (ldb/built-in? page)))
      page)))

(defn- new-tag-prefix
  "\"New tag:\", the combobox create row's lead. The renderer finds create
   rows by this prefix."
  []
  (t :cmdk.tag-picker/new-tag))

(defn- picker-rows
  "Popover rows for the token text `q`: matching tags, then \"Convert … to
   tag\" or \"New tag: …\" last so ↵ never makes a tag by accident."
  [catalog q]
  (let [q (string/trim (or q ""))]
    (when-not (string/blank? q)
      (let [ranked (take max-rows (tag-tokens/rank q catalog))
            exact? (some #(zero? (:match %)) ranked)
            page (when-not exact? (plain-page q))]
        (cond-> (vec ranked)
          page
          (conj {:block/uuid (:block/uuid page)
                 :block/title q
                 :page? true
                 :convert-page-to-tag? true
                 :friendly-title (t :page.convert/page-to-tag-action q)})
          (and (not exact?) (not page))
          (conj {:label (str (new-tag-prefix) " " q)
                 :new-tag? true
                 :tag-name q}))))))

(defonce ^:private *typo (atom nil))

(defn- typo-in
  "The first #tag in `value` that names no tag but looks like a typo of one:
   {:token :tag}. Depends on the text and catalog only (not the caret), so
   it is kept until either changes: the scan touches every tag."
  [value tokens catalog]
  (let [[value' catalog' typo] @*typo]
    (if (and (= value value') (identical? catalog catalog'))
      typo
      (let [typo (some (fn [token]
                         (when (and (tag-tokens/tag-token? token)
                                    (not (tag-by-name catalog (:name token))))
                           (when-let [tag (tag-tokens/did-you-mean (:name token) catalog)]
                             {:token token :tag tag})))
                       tokens)]
        (reset! *typo [value catalog typo])
        typo))))

(defn- compute-model
  [value caret open? composing? idx catalog]
  (let [tokens (tag-tokens/parse value)
        active (when (and open? (not composing?))
                 (tag-tokens/token-at-caret tokens caret))
        q (some-> active :name)
        rows (when active (picker-rows catalog q))
        idx (if (seq rows) (min idx (dec (count rows))) 0)
        chosen (nth rows idx nil)
        ghost (when (and active
                         (= caret (:end active) (count value))
                         (not (:new-tag? chosen))
                         (not (:convert-page-to-tag? chosen)))
                (when-let [suffix (tag-tokens/ghost-suffix q chosen)]
                  (if (and (:bracket? active) (not (:closed? active)))
                    (str suffix "]]")
                    suffix)))
        typo (when-not active (typo-in value tokens catalog))]
    {:value value
     :caret caret
     :composing? composing?
     :tokens tokens
     :active active
     :q q
     :rows rows
     :idx idx
     :chosen chosen
     :ghost ghost
     :typo typo
     :catalog catalog}))

(defn model
  "What the input, layer, popover and footer show right now. The layer,
   popover, footer, create row and key handler all ask on every keystroke, so
   the last answer is kept until one of its inputs changes."
  [{:keys [input* open?* composing?* caret* idx* catalog* model-cache*]}]
  (let [k [(or @input* "") @caret* @open?* @composing?* @idx*]
        catalog (or @catalog* [])
        [k' catalog' m] @model-cache*]
    (if (and (= k k') (identical? catalog catalog'))
      m
      (let [m (apply compute-model (conj k catalog))]
        (reset! model-cache* [k catalog m])
        m))))

;; Rewriting the input ---------------------------------------------------------

(defn- input-el [ctx] @(:input-ref ctx))

(defn- set-caret!
  [ctx caret]
  (when-let [el (input-el ctx)]
    (.setSelectionRange el caret caret)
    (reset! (:caret* ctx) caret)))

(defn close!
  [ctx]
  (reset! (:open?* ctx) false))

(defn- open!
  [ctx]
  ;; Tags made elsewhere since the Omnibox mounted (a sidebar search stays
  ;; mounted) show up from here on; an unchanged db costs nothing.
  (load-catalog! ctx :if-changed? true)
  (reset! (:idx* ctx) 0)
  (reset! (:open?* ctx) true))

(defn- write-tag!
  "Replace `token` with `tag-name` and put the caret after it. Typed into the
   input as an edit, so ⌘Z undoes it like any other."
  [ctx token tag-name]
  (let [^js el (input-el ctx)
        [value caret] (tag-tokens/replace-token @(:input* ctx) token tag-name)]
    (when-not (and el
                   (do (.focus el)
                       (.setSelectionRange el (:start token) (:end token))
                       (js/document.execCommand "insertText" false (tag-tokens/->text tag-name)))
                   (= value (.-value el)))
      ((:set-input! ctx) value))
    (set-caret! ctx caret)
    ;; Chrome doesn't scroll a programmatic caret into view
    (when (and el (= caret (count value)))
      (set! (.-scrollLeft el) (.-scrollWidth el)))))

(defn choose!
  "Pick a popover row: an existing tag is written in its real spelling; a new
   tag keeps the typed text; converting a page makes it a tag first."
  [ctx row]
  (let [{:keys [active]} (model ctx)]
    (when active
      (cond
        (:new-tag? row)
        nil

        (:convert-page-to-tag? row)
        (when-let [page (db/entity [:block/uuid (:block/uuid row)])]
          (p/do!
           (db-page-handler/convert-page-to-tag! page)
           (load-catalog! ctx)))

        :else
        (write-tag! ctx active (:block/title row)))
      (close! ctx))))

(defn swap-typo!
  "Switch the token a \"Did you mean\" row is about to its suggestion."
  [ctx]
  (when-let [{:keys [token tag]} (:typo (model ctx))]
    (write-tag! ctx token (:block/title tag))
    true))

;; Events ----------------------------------------------------------------------

(def ^:private reopen-input-types
  #{"deleteContentBackward" "deleteWordBackward" "deleteSoftLineBackward"
    "deleteHardLineBackward"})

(defn on-input!
  "After the input value changed (not while composing): typing `#` or ⌫ into
   a token opens the popover; leaving the token closes it. Paste, undo and
   other edits never open it."
  [ctx ^js e]
  (when-let [el (input-el ctx)]
    (let [caret (.-selectionStart el)
          _ (reset! (:caret* ctx) caret)
          native (some-> e .-nativeEvent)
          input-type (some-> native .-inputType)
          data (some-> native .-data)
          token (tag-tokens/token-at-caret (tag-tokens/parse (.-value el)) caret)]
      ;; A pasted tag may have been made since the list was read.
      (when (and token (= input-type "insertFromPaste"))
        (load-catalog! ctx :if-changed? true))
      (cond
        @(:open?* ctx)
        (if token (reset! (:idx* ctx) 0) (close! ctx))

        (and token
             (or (and (= input-type "insertText") (= data "#"))
                 (contains? reopen-input-types input-type)))
        (open! ctx)))))

(defn on-composition-start!
  [ctx]
  (reset! (:composing?* ctx) true))

(defn on-composition-end!
  "An IME committed `data`. Some (Rime, some Pinyin layouts) send `#` this
   way, alone or with what follows, so a commit that typed the token's `#`
   opens the popover as typing it would."
  [ctx data]
  (reset! (:composing?* ctx) false)
  (when-let [el (input-el ctx)]
    (let [caret (.-selectionStart el)
          token (tag-tokens/token-at-caret (tag-tokens/parse (.-value el)) caret)]
      (reset! (:caret* ctx) caret)
      (cond
        (nil? token)
        (close! ctx)

        @(:open?* ctx)
        nil

        (and (string? data)
             (string/includes? data "#")
             (>= (:start token) (- caret (count data))))
        (open! ctx)))))

(defn on-selection-change!
  "The caret moved (arrows, Home/End, clicks): follow it, and close the
   popover once it leaves the token. Moving never opens it."
  [ctx]
  (when-let [el (input-el ctx)]
    (when (= el (.-activeElement js/document))
      (let [caret (.-selectionStart el)]
        (when (not= caret @(:caret* ctx))
          (reset! (:caret* ctx) caret)
          (when (and @(:open?* ctx)
                     (not (tag-tokens/token-at-caret (tag-tokens/parse (.-value el)) caret)))
            (close! ctx)))))))

(defn- token-el-at-point
  [^js layer x y]
  (some (fn [^js el]
          (let [r (.getBoundingClientRect el)]
            (when (and (<= (- (.-left r) 2) x (+ (.-right r) 2))
                       (<= (.-top r) y (.-bottom r)))
              el)))
        (some-> layer (.querySelectorAll "[data-token-start]") array-seq)))

(defn on-click!
  "A click inside a token reopens it for editing; elsewhere closes."
  [ctx ^js e]
  (let [layer (some-> (input-el ctx) .-parentNode (.querySelector ".cp__cmdk-tag-layer"))
        el (input-el ctx)]
    (when el
      (reset! (:caret* ctx) (.-selectionStart el))
      (if (and (= (.-selectionStart el) (.-selectionEnd el))
               (token-el-at-point layer (.-clientX e) (.-clientY e))
               (tag-tokens/token-at-caret (tag-tokens/parse (.-value el)) (.-selectionStart el)))
        (open! ctx)
        (close! ctx)))))

(defn- skip-token!
  "←/→ step over a whole closed token, so a pill moves like one character."
  [ctx ^js e dir]
  (let [el (input-el ctx)
        start (.-selectionStart el)]
    (when (and (= start (.-selectionEnd el))
               (not (.-shiftKey e)) (not (.-altKey e)) (not (.-metaKey e)) (not (.-ctrlKey e)))
      (when-let [token (some (fn [token]
                               (when (and (tag-tokens/tag-token? token)
                                          (if (= dir :right)
                                            (= start (:start token))
                                            (= start (:end token))))
                                 token))
                             (tag-tokens/parse (.-value el)))]
        (util/stop e)
        (set-caret! ctx (if (= dir :right) (:end token) (:start token)))
        true))))

(defn- scroll-chosen-into-view!
  [idx]
  (some-> (js/document.getElementById (str "ac-" idx))
          (.scrollIntoView #js {:block "nearest"})))

(defn keydown!
  "Keys the tag picker owns. Returns true when it handled `e`; the Omnibox
   then leaves the key alone. With the popover open ↑↓ move its highlight,
   ↵ picks (or, when the token already is that tag, falls through so ↵ runs
   the highlighted result), ⇥ accepts the ghost; ⇧↵ and ⌘↵ close it and
   fall through. ⇥ also swaps a \"Did you
   mean\" suggestion. ←/→ step over pills."
  [ctx ^js e]
  (let [k (.-key e)
        ctrl? (.-ctrlKey e)
        {:keys [composing? active rows idx chosen ghost typo q]} (model ctx)]
    (cond
      (or composing? (util/native-event-is-composing? e))
      false

      ;; ⌘↑↓ stay the Omnibox's show more / show less
      (and active (seq rows)
           (or (and (or (= k "ArrowDown") (= k "ArrowUp"))
                    (not (util/meta-key? e)))
               (and ctrl? (or (= k "n") (= k "p")))))
      (let [n (count rows)
            next-idx (mod (+ idx (if (or (= k "ArrowDown") (= k "n")) 1 -1)) n)]
        (util/stop e)
        (reset! (:idx* ctx) next-idx)
        (scroll-chosen-into-view! next-idx)
        true)

      ;; ⇧↵ and ⌘↵ keep their Omnibox meaning (open in the sidebar).
      (and active (= k "Enter")
           (or (.-shiftKey e) (.-metaKey e) ctrl? (.-altKey e)))
      (do (close! ctx) false)

      (and active (= k "Enter"))
      (cond
        (and chosen (not (:new-tag? chosen)) (not (:convert-page-to-tag? chosen))
             (= (:block/title chosen) q))
        (do (close! ctx) false)

        chosen
        (do (util/stop e) (choose! ctx chosen) true)

        :else
        (do (close! ctx) false))

      (and (= k "Tab") (not (.-shiftKey e)) active ghost)
      (do (util/stop e)
          (write-tag! ctx active (:block/title chosen))
          (reset! (:idx* ctx) 0)
          true)

      (and (= k "Tab") (not (.-shiftKey e)) (not active) typo)
      (do (util/stop e) (swap-typo! ctx))

      ;; Nothing to complete: keep focus (and the picker) in the input.
      (and (= k "Tab") active)
      (do (util/stop e) true)

      ;; The popover normally takes Esc itself (Radix, before this runs);
      ;; this covers an Esc that reaches us while it is still opening.
      (and (= k "Escape") @(:open?* ctx) (not (shui/popup-escape-handled? e)))
      (do (util/stop e) (close! ctx) true)

      (and (not active) (= k "ArrowRight"))
      (boolean (skip-token! ctx e :right))

      (and (not active) (= k "ArrowLeft"))
      (boolean (skip-token! ctx e :left))

      :else false)))

;; Rendering: colour layer -----------------------------------------------------

(def ^:private layer-bleed
  "How far (px) the layer reaches past the input's text box, so a pill's fill
   isn't cut where no text is clipped."
  4)

(def ^:private copied-styles
  ["fontFamily" "fontSize" "fontWeight" "fontStyle" "fontStretch" "fontVariant"
   "fontFeatureSettings" "fontVariationSettings" "fontKerning" "fontOpticalSizing"
   "letterSpacing" "wordSpacing" "textIndent" "textTransform" "textRendering"
   "lineHeight" "paddingTop" "paddingBottom" "direction" "tabSize"])

(defn- token-class
  [token active catalog]
  (cond
    (= token active) "is-typing"
    (not (tag-tokens/tag-token? token)) nil
    (tag-by-name catalog (:name token)) "is-tag"
    :else "is-new"))

(defn- token-node
  [value token cls]
  (let [text (subs value (:start token) (:end token))]
    [:span.cp__cmdk-tag {:key (str "t" (:start token))
                         :class cls
                         :data-token-start (:start token)}
     (if (:bracket? token)
       (let [inner-end (if (:closed? token) (- (count text) 2) (count text))]
         [:<>
          "#"
          [:span.cp__cmdk-tag-bracket "[["]
          (subs text 3 inner-end)
          (when (:closed? token) [:span.cp__cmdk-tag-bracket "]]"])])
       text)]))

(defn- layer-nodes
  [{:keys [value tokens active ghost catalog]}]
  (loop [pos 0 [token & more] tokens acc []]
    (if token
      (let [cls (token-class token active catalog)
            acc (cond-> acc
                  (< pos (:start token)) (conj [:span {:key (str "p" pos)} (subs value pos (:start token))]))
            acc (if cls
                  (conj acc (token-node value token cls))
                  (conj acc [:span {:key (str "p" (:start token))} (subs value (:start token) (:end token))]))
            acc (cond-> acc
                  (and ghost (= token active)) (conj [:span.cp__cmdk-tag-ghost {:key "ghost"} ghost]))]
        (recur (:end token) more acc))
      (cond-> acc
        (< pos (count value)) (conj [:span {:key (str "p" pos)} (subs value pos)])))))

(defn- token-rect
  [ctx start]
  (some-> (input-el ctx) .-parentNode
          (.querySelector (str ".cp__cmdk-tag-layer [data-token-start='" start "']"))
          .getBoundingClientRect))

(defn- popover-anchor
  "Where the popover hangs: under the token's `#`, kept within the input when
   the token runs past its edge."
  [ctx ^js r]
  (let [^js ir (.getBoundingClientRect (input-el ctx))
        x (-> (- (.-left r) 6) (max (.-left ir)) (min (- (.-right ir) 6)))]
    [x (.-top r) 1 (.-height r)]))

(defn- reposition-popover!
  "The input scrolled or the window resized: move an open popover with its
   token."
  [ctx]
  (when (and @(:open?* ctx) (input-el ctx))
    (when-let [[_ config] (shui-popup/get-popup popup-id)]
      (when-let [r (some->> (model ctx) :active :start (token-rect ctx))]
        (let [anchor (popover-anchor ctx r)]
          (when (not= anchor (:position config))
            (shui-popup/update-popup! popup-id :position anchor)))))))

(defn layer-active?
  "Whether the layer draws the text (so the input's own text is hidden)."
  [{:keys [composing? tokens active]}]
  (and (not composing?)
       (some #(or (tag-tokens/tag-token? %) (= % active)) tokens)))

(hsx/defc tag-layer
  "The colour layer: the input's text again, with `#tag` tokens drawn as
   pills. It sits behind the transparent input, copies its font metrics and
   follows its horizontal scroll, so glyphs and caret line up."
  [ctx]
  (let [[_input] (hooks/use-atom (:input* ctx))
        [_caret] (hooks/use-atom (:caret* ctx))
        [_open?] (hooks/use-atom (:open?* ctx))
        [_composing?] (hooks/use-atom (:composing?* ctx))
        [_idx] (hooks/use-atom (:idx* ctx))
        [_catalog] (hooks/use-atom (:catalog* ctx))
        *layer (hooks/use-ref nil)
        *text (hooks/use-ref nil)
        m (model ctx)
        active? (layer-active? m)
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
                                  pad-left (js/parseFloat (.-paddingLeft cs))
                                  pad-right (js/parseFloat (.-paddingRight cs))
                                  border-left (js/parseFloat (.-borderLeftWidth cs))
                                  border-right (js/parseFloat (.-borderRightWidth cs))]
                              (doseq [k copied-styles]
                                (aset (.-style layer) k (aget cs k)))
                              (set! (.. layer -style -left) (str (- (+ pad-left border-left) layer-bleed) "px"))
                              (set! (.. layer -style -right) (str (- (+ pad-right border-right) layer-bleed) "px"))
                              (set! (.. layer -style -paddingLeft) (str layer-bleed "px"))
                              (set! (.. layer -style -paddingTop) (str (+ (js/parseFloat (.-paddingTop cs))
                                                                          (js/parseFloat (.-borderTopWidth cs))) "px"))))))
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
               on-resize (fn [] (copy-metrics!) (sync!))
               ;; the input's own size (the dialog animates its width), as
               ;; well as the window's
               observer (js/ResizeObserver. on-resize)]
           (.addEventListener el "scroll" on-scroll)
           (.addEventListener js/document "selectionchange" on-sel)
           (.addEventListener js/window "resize" on-resize)
           (.observe observer el)
           #(do (.removeEventListener el "scroll" on-scroll)
                (.removeEventListener js/document "selectionchange" on-sel)
                (.removeEventListener js/window "resize" on-resize)
                (.disconnect observer)))))
     [])
    [:div.cp__cmdk-tag-layer {:ref *layer
                              :aria-hidden true
                              :style {:visibility (if active? "visible" "hidden")}}
     [:div.cp__cmdk-tag-layer-text {:ref *text}
      (when active? (layer-nodes m))]]))

;; Rendering: popover ----------------------------------------------------------

(defn- tag-icon
  "A tag row's icon as the tag shows it: its own icon, else the default `#`."
  [row]
  (or (some-> (:block/uuid row) (#(db/entity [:block/uuid %])) icon-component/get-node-icon)
      "hash"))

(defn- item-renderer-config
  "The shared combobox row, configured like `select`'s: the tag's icon in
   front, and the :create tile for \"New tag:\"."
  [q]
  {:icon-fn (fn [row]
              (cond
                (:new-tag? row) "plus"
                (:convert-page-to-tag? row) "file"
                :else (let [icon (tag-icon row)]
                        (cond
                          (string? icon) icon
                          (= :tabler-icon (:type icon)) (:id icon)
                          ;; emoji/text/avatar icons draw through :rich-icon-fn
                          :else nil))))
   :rich-icon-fn (fn [row]
                   (when-not (or (:new-tag? row) (:convert-page-to-tag? row))
                     (let [icon (tag-icon row)]
                       (when (and (map? icon) (not= :tabler-icon (:type icon)))
                         icon))))
   :icon-variant-fn (fn [row] (if (:new-tag? row) :create :default))
   :new-item-patterns [(new-tag-prefix)]
   :text-fn (fn [row] (or (:friendly-title row) (:label row) (:block/title row)))
   :highlight-query? true
   :query-fn (fn [] q)
   :highlight-fn (fn [query text] (search-handler/highlight-exact-query text query))
   :on-pointer-down util/stop-propagation
   :gap-size 3})

(defn- row-render
  "The shared combobox row, plus the tag's page count on the right."
  [config row chosen?]
  [:div.flex.flex-row.items-center.gap-3.w-full
   [:div.flex-1.min-w-0 (item-renderer/render-item row chosen? config)]
   (when-let [n (:page-count row)]
     [:span.text-xs.text-gray-10.tabular-nums.shrink-0 n])])

(hsx/defc picker-content
  [ctx]
  (let [[_input] (hooks/use-atom (:input* ctx))
        [_caret] (hooks/use-atom (:caret* ctx))
        [_catalog] (hooks/use-atom (:catalog* ctx))
        {:keys [rows q]} (model ctx)
        config (item-renderer-config q)]
    (combobox/combobox
     rows
     {:show-search-input? false
      :current-idx* (:idx* ctx)
      :on-chosen (fn [row _e] (choose! ctx row))
      :item-render (fn [row chosen?] (row-render config row chosen?))
      :empty-placeholder [:div.text-gray-11.text-sm.px-3.py-2 (t :editor/search-for-tag)]})))

(hsx/defc tag-picker
  "Opens the editor's # popover under the token being edited."
  [ctx]
  (let [[open?] (hooks/use-atom (:open?* ctx))
        [composing?] (hooks/use-atom (:composing?* ctx))
        [_input] (hooks/use-atom (:input* ctx))
        [_caret] (hooks/use-atom (:caret* ctx))
        {:keys [active]} (model ctx)
        start (:start active)
        show? (and open? (not composing?) (some? start))]
    (hooks/use-effect!
     (fn []
       (if show?
         (let [show! (fn []
                       (when-let [r (and @(:open?* ctx)
                                         (not @(:composing?* ctx))
                                         (token-rect ctx start))]
                         (shui/popup-show!
                          (popover-anchor ctx r)
                          (fn [_] (picker-content ctx))
                          {:id popup-id
                           :align :start
                           :target (input-el ctx)
                           :force-popover? true
                           ;; Hidden for an IME composition isn't closed: it
                           ;; comes back when the composition ends.
                           :on-after-hide #(when-not @(:composing?* ctx)
                                             (reset! (:open?* ctx) false))
                           :content-props {:onOpenAutoFocus #(.preventDefault %)
                                           ;; its anchor moves as the input scrolls
                                           :update-position-strategy "always"
                                           :onCloseAutoFocus #(.preventDefault %)
                                           :data-editor-popup-ref "cmdk-tag-search"
                                           ;; Clicks in the input are its own business
                                           ;; (a click inside a token keeps it open).
                                           :onPointerDownOutside
                                           (fn [^js e]
                                             (if (= (.-target e) (input-el ctx)) false true))}})))
               ;; After the layer has drawn the token. A close before then (Esc
               ;; right after #) cancels it, or the popover would open orphaned.
               frame (js/requestAnimationFrame show!)]
           #(js/cancelAnimationFrame frame))
         (do (shui/popup-hide! popup-id) js/undefined)))
     [show? start])
    (hooks/use-effect!
     (fn [] #(shui/popup-hide! popup-id))
     [])
    nil))

;; Footer ----------------------------------------------------------------------

(defn tag-text
  "A tag as it reads in rows and buttons: `#Name`."
  [tag-name]
  (str "#" tag-name))

(defn footer
  "Footer tip and primary action while the tag picker or a typo row shows,
   or nil to keep the Omnibox's own. `:tip` is `[template args]` for the
   Omnibox's tip line."
  [ctx]
  (let [{:keys [active rows chosen ghost typo]} (model ctx)
        arrows (shui/shortcut ["up" "down"] {:style :compact})
        tab (shui/shortcut "tab" {:style :compact})]
    (cond
      active
      {:tip (cond
              (and (= 1 (count rows)) (:new-tag? chosen))
              [(t :cmdk.tip/keep-text) []]

              ghost
              [(t :cmdk.tip/choose-tag-complete) [arrows tab]]

              :else
              [(t :cmdk.tip/choose-tag) [arrows]])
       ;; When the token already is the chosen tag, ↵ runs the Omnibox's
       ;; own row (see keydown!), so its button stays.
       :primary (when (and chosen
                           (not (and (not (:new-tag? chosen))
                                     (not (:convert-page-to-tag? chosen))
                                     (= (:block/title chosen) (:q (model ctx))))))
                  {:text (cond
                           (:new-tag? chosen) (t :cmdk.action/use-new-tag)
                           (:convert-page-to-tag? chosen) (:friendly-title chosen)
                           :else (t :cmdk.action/use-tag (tag-text (:block/title chosen))))
                   :shortcut ["return"]
                   :on-click #(choose! ctx chosen)})}

      typo
      {:tip [(t :cmdk.tip/switch-tag) [tab (tag-text (:block/title (:tag typo)))]]})))
