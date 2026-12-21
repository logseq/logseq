(ns frontend.components.combobox.item-renderer
  "Unified item renderer for combobox components.
   Handles icons, breadcrumbs, new items, query highlighting, multi-select,
   right-side checkboxes, shortcuts, and embeds."
  (:require
   [cljs.core.match :refer [match]]
   [clojure.string :as string]
   [frontend.components.icon :as icon-component]
   [frontend.components.list-item-icon :as list-item-icon]
   [frontend.context.i18n :as i18n :refer [t]]
   [frontend.extensions.video.youtube :as youtube]
   [frontend.ui :as ui]
   [frontend.util :as util]
   [frontend.util.text :as text-util]
   [logseq.common.util :as common-util]
   [logseq.shui.ui :as shui]))

(defn- extract-icon
  "Extract icon name from item using icon-fn or icon-key."
  [item {:keys [icon-fn icon-key icon]}]
  (cond
    icon-fn (icon-fn item)
    icon-key (get item icon-key)
    icon icon
    :else nil))

(defn- extract-icon-variant
  "Determine icon variant based on item and config."
  [item {:keys [icon-variant icon-variant-fn new-item-patterns]}]
  (cond
    icon-variant-fn (icon-variant-fn item)
    icon-variant icon-variant
    (some (fn [pattern]
            (let [text (if (map? item) (or (:label item) (:value item) (:text item)) (str item))]
              (and (string? text) (string/starts-with? text pattern))))
          new-item-patterns)
    :create
    :else :default))

(defn- is-new-item?
  "Check if item is a 'new' item based on patterns."
  [item {:keys [new-item-patterns]}]
  (when (seq new-item-patterns)
    (let [text (if (map? item) (or (:label item) (:value item) (:text item) (:block/title item)) (str item))]
      (and (string? text)
           (some #(string/starts-with? text %) new-item-patterns)))))

(defn- extract-new-item-text
  "Extract the text after 'New option:' or similar pattern, or quoted text from 'Convert \"text\" to property'."
  [item pattern]
  (let [text (if (map? item) (or (:label item) (:value item) (:text item) (:block/title item)) (str item))]
    (when (and (string? text) (string/starts-with? text pattern))
      (if (= pattern "Convert")
        ;; Extract quoted text from "Convert \"text\" to property"
        (when-let [match (re-find #"Convert\s+\"([^\"]+)\"\s+to\s+property" text)]
          (second match))
        ;; Extract text after pattern like "New option: " using string operations instead of regex
        ;; to avoid issues with special regex characters like +
        (let [prefix-len (+ (count pattern) 1)] ; +1 for the space after pattern
          (when (> (count text) prefix-len)
            (subs text prefix-len)))))))

(defn- highlight-query
  "Highlight query terms in text."
  [text query highlight-fn]
  (if (and (string? query) (not (string/blank? query)) highlight-fn)
    (highlight-fn query text)
    (if (string? text) [:span text] text)))

(defn- check-indicator
  "shui/checkbox's look without its button. A row is the control (an option
  says it's checked, a click on it toggles), so it holds no other one: no
  role, not focusable. Classes and markup as shui/checkbox draws them,
  `ui__check-indicator` for its unchecked border."
  [checked? disabled?]
  [:span {:class (str "ui__check-indicator h-4 w-4 shrink-0 rounded-sm border border-primary ring-offset-background data-[state=checked]:bg-primary data-[state=checked]:text-primary-foreground mr-1"
                      (when disabled? " cursor-not-allowed opacity-50"))
          :data-state (if checked? "checked" "unchecked")}
   (when checked?
     [:span {:class "flex items-center justify-center text-current"
             :data-state "checked"}
      [:svg {:xmlns "http://www.w3.org/2000/svg"
             :width "24"
             :height "24"
             :view-box "0 0 24 24"
             :fill "none"
             :stroke "currentColor"
             :stroke-width "2"
             :stroke-linecap "round"
             :stroke-linejoin "round"
             :class "h-4 w-4"}
       [:path {:d "M20 6 9 17l-5-5"}]]])])

(defn- render-left-checkbox
  "Render checkbox on the left side for multi-select."
  [item _chosen? {:keys [multi-select? selected-choices extract-value-fn]}]
  (when multi-select?
    (let [value (if extract-value-fn (extract-value-fn item) (:value item))]
      (check-indicator (contains? selected-choices value) (:disabled? item)))))

(defn- render-right-checkbox
  "Render checkbox on the right side."
  [item chosen? {:keys [right-checkbox-fn]}]
  (when right-checkbox-fn
    (let [checkbox-data (right-checkbox-fn item)]
      (when checkbox-data
        (shui/checkbox (merge {:class "ml-auto"}
                              checkbox-data))))))

(defn- render-right-shortcut
  "Render keyboard shortcut on the right side.
   Hover state is handled via CSS :hover pseudo-class."
  [item chosen? _hover? {:keys [shortcut-fn shortcut-key]}]
  (when-let [shortcut (cond
                        shortcut-fn (shortcut-fn item)
                        shortcut-key (get item shortcut-key)
                        :else nil)]
    [:div {:class "flex gap-1 shui-shortcut-row items-center ml-auto"
           :style {:opacity (if chosen? 1 0.9)
                   :min-height "20px"
                   :flex-wrap "nowrap"}}
     (shui/shortcut shortcut {:interactive? false
                              :aria-hidden? true})]))

(defn- render-video-embed
  "Render video embed from URL. Uses youtube component for YouTube (same as macro-video-cp)."
  [url]
  (if (common-util/url? url)
    (let [results (text-util/get-matched-video url)
          src (match results
                [_ _ _ (:or "youtube.com" "youtu.be" "y2u.be") _ id _]
                (if (= (count id) 11)
                  ["youtube-player" id]
                  ;; Fallback: construct embed URL even if ID length is unexpected
                  (str "https://www.youtube.com/embed/" id))

                [_ _ _ "youtube-nocookie.com" _ id _]
                (str "https://www.youtube-nocookie.com/embed/" id)

                [_ _ _ "loom.com" _ id _]
                (str "https://www.loom.com/embed/" id)

                [_ _ _ (_ :guard #(string/ends-with? % "vimeo.com")) _ id _]
                (str "https://player.vimeo.com/video/" id)

                [_ _ _ "bilibili.com" _ id & query]
                (str "https://player.bilibili.com/player.html?bvid=" id "&high_quality=1&autoplay=0"
                     (when-let [page (second query)]
                       (str "&page=" page)))

                :else
                url)]
      (if (and (coll? src)
               (= (first src) "youtube-player"))
        ;; For YouTube, use youtube.com with enablejsapi=1 exactly as breadcrumbs do
        ;; This matches the working breadcrumb implementation
        (let [video-id (last src)
              t (re-find #"&t=(\d+)" url)
              width (min (- (util/get-width) 96) 560) ; Same as youtube component
              height (int (* width (/ 315 560)))
              embed-url (str "https://www.youtube.com/embed/" video-id "?enablejsapi=1"
                             (when (seq t) (str "&start=" (nth t 1))))]
          [:iframe.aspect-video
           {:key (str "youtube-embed-" video-id) ; Stable key prevents recreation
            :id (str "youtube-player-" video-id)
            :allow-full-screen "allowfullscreen"
            :allow "accelerometer; autoplay; clipboard-write; encrypted-media; gyroscope; picture-in-picture"
            :frame-border "0"
            :src embed-url
            :height height
            :width width}])
        (when src
          (let [width (min (- (util/get-width) 96) 400) ; Smaller width for combobox
                height (int (* width (/ (if (string/includes? src "player.bilibili.com")
                                          360 315)
                                        560)))]
            [:iframe
             {:allow-full-screen "allowfullscreen"
              :allow "accelerometer; autoplay; clipboard-write; encrypted-media; gyroscope; picture-in-picture"
              :frame-border "0"
              :src src
              :width width
              :height height}]))))
    nil))

(defn- parse-embed-macro
  "Parse embed macro from text like {{video ...}} or {{tweet ...}}.
   Returns [embed-hiccup remaining-text] or [nil text] if no embed found."
  [text]
  (when (string? text)
    (if-let [match (re-find #"^\{\{(video|tweet|twitter)\s+([^}]+)\}\}(.*)$" text)]
      (let [[_ macro-name url remaining] match
            embed-hiccup (cond
                           (= macro-name "video")
                           (render-video-embed url)

                           (contains? #{"tweet" "twitter"} macro-name)
                           (let [id-regex #"/status/(\d+)"]
                             (when-let [id (cond
                                             (<= (count url) 15) url
                                             :else
                                             (last (re-find id-regex url)))]
                               (ui/tweet-embed id)))

                           :else nil)]
        (if embed-hiccup
          [embed-hiccup (string/trim remaining)]
          [nil text]))
      [nil text])))

(defn- render-content
  "Render the main content area (text, highlighting, embeds, etc.)."
  [item chosen? {:keys [text-fn highlight-query? query-fn highlight-fn gap-size] :as config}]
  (let [text (cond
               text-fn (text-fn item)
               (map? item) (or (:label item) (:text item) (:value item) (:block/title item))
               :else (str item))
        query (when highlight-query? (query-fn))
        gap-class (case gap-size
                    1 "gap-1"
                    2 "gap-2"
                    3 "gap-3"
                    "gap-3")]
    (if (is-new-item? item config)
      ;; Render "New option:", "New page:", or "Convert" style
      (let [raw-text (if (map? item) (or (:label item) (:value item) (:text item) (:block/title item)) (str item))
            pattern (first (filter #(and (string? raw-text) (string/starts-with? raw-text %))
                                   (:new-item-patterns config)))
            new-text (when pattern (extract-new-item-text item pattern))
            ;; the pattern's own colon (a locale's may be "：" or " :"), else one
            display-pattern (if (re-find #"[:：]$" pattern) pattern (str pattern ":"))]
        (if (= pattern "Convert")
          ;; "Convert \"text\" to property", with the page name set off
          [:div {:class "flex flex-row items-center whitespace-nowrap text-gray-12"}
           (if new-text
             (i18n/interpolate-rich-text-node (t :property/convert-page-to-property)
                                              [[:span.text-gray-11 new-text]])
             raw-text)]
          ;; Regular "New option:" or "New page:" style - use gap instead of space
          [:div {:class "flex flex-row items-center whitespace-nowrap gap-1"}
           [:span.text-gray-12 display-pattern]
           (when new-text
             ;; typed text that doesn't exist yet, in the locale's quotes
             [:span.text-gray-11 (t :select/quoted-value new-text)])]))
      ;; Regular content with optional highlighting and embeds
      (if (vector? text)
        text ; Already hiccup
        (let [[embed-hiccup remaining-text] (parse-embed-macro text)
              highlighted-text (highlight-query remaining-text query highlight-fn)]
          (if embed-hiccup
            [:div.flex.flex-col.gap-1
             embed-hiccup
             (when (and remaining-text (not (string/blank? remaining-text)))
               highlighted-text)]
            highlighted-text))))))

(defn- render-rich-icon
  "Render a rich page icon (avatar, image, emoji, text) in a 20x20 container.
   Returns nil if node-icon is not a map."
  [node-icon]
  (when (map? node-icon)
    [:span.flex-shrink-0.inline-flex.items-center.justify-center
     {:style {:width 20 :height 20}}
     (icon-component/icon node-icon
                          {:size (if (contains? #{:avatar :image} (:type node-icon)) 20 16)})]))

(defn render-item
  "Unified item renderer for combobox components.
   Returns hiccup for rendering a combobox item.

   Config options:
   - :icon-fn (fn [item] icon-name) or :icon-key :icon or :icon string
   - :icon-variant :default|:create|:raw|:checkbox or :icon-variant-fn (fn [item] variant)
   - :rich-icon-fn (fn [item] icon-map-or-nil) - renders page icon (avatar/emoji/text/image)
     between the type icon and text content. Return a map for rich rendering, nil to skip.
   - :show-breadcrumbs? boolean
   - :breadcrumb-fn (fn [item] breadcrumb-hiccup)
   - :new-item-patterns [\"New page:\" \"New option:\"] - patterns to detect new items
   - :highlight-query? boolean
   - :query-fn (fn [] current-query-string)
   - :highlight-fn (fn [query text] highlighted-hiccup)
   - :multi-select? boolean - show checkbox on left for multi-select
   - :selected-choices set - selected values for multi-select
   - :extract-value-fn (fn [item] value) - extract value for multi-select
   - :right-checkbox-fn (fn [item] {:checked? bool :on-checked-change fn}) - checkbox on right
   - :shortcut-fn (fn [item] shortcut) or :shortcut-key :shortcut - shortcut on right
   - :text-fn (fn [item] text-content) - extract text from item
   - :header-fn (fn [item] header-hiccup) - header above item (or use :header key in item)
   - :gap-size 1|2|3 - spacing between icon and text (default 3)
   - :embed-renderer (fn [item] embed-hiccup) - render embeds
   - :class string - additional classes for row"
  [item chosen? config]
  (let [icon-name (extract-icon item config)
        icon-variant (extract-icon-variant item config)
        ;; Evaluate rich-icon-fn eagerly in the let block (not inside hiccup)
        ;; to avoid silent failures in React's render cycle
        rich-icon-hiccup (when-let [f (:rich-icon-fn config)]
                           (try
                             (when-let [node-icon (f item)]
                               (render-rich-icon node-icon))
                             (catch :default _e nil)))
        item-header (:header item)
        header-fn-result (when (:header-fn config) ((:header-fn config) item))
        ;; If show-breadcrumbs? is true, use :header as breadcrumb, otherwise as header
        breadcrumb (when (:show-breadcrumbs? config)
                     (or item-header ; Use :header as breadcrumb if available
                         (when (:breadcrumb-fn config)
                           ((:breadcrumb-fn config) item))))
        header (when (not (:show-breadcrumbs? config))
                 (or item-header header-fn-result))
        gap-size (or (:gap-size config) 3)
        gap-class (case gap-size
                    1 "gap-1"
                    2 "gap-2"
                    3 "gap-3"
                    "gap-3")
        row-content [:div.flex.flex-row.items-center.justify-between.w-full
                     {:class (when chosen? "chosen")
                      :on-pointer-down (when (:on-pointer-down config) #((:on-pointer-down config) %))}
                     ;; Left side: checkbox (multi-select), type icon, page icon, content
                     [:div {:class (str "flex flex-row items-center " gap-class)}
                      (render-left-checkbox item chosen? config)
                      (when icon-name
                        (list-item-icon/root {:variant icon-variant
                                              :icon icon-name}))
                      rich-icon-hiccup
                      (render-content item chosen? (assoc config :gap-size gap-size))]
                     ;; Right side: shortcut or checkbox (hover handled via CSS)
                     (or (render-right-shortcut item chosen? false config) ; Use false for hover, CSS will handle it
                         (render-right-checkbox item chosen? config))]]
    (if (or header breadcrumb)
      [:div.flex.flex-col.gap-1
       {:class (or (:class config) "")}
       (when breadcrumb
         [:div.combobox-breadcrumb.text-xs.opacity-70.mb-1
          breadcrumb])
       (when header
         header)
       row-content]
      [:div {:class (or (:class config) "")}
       row-content])))

