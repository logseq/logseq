(ns logseq.shui.select.core
  (:require [io.factorhouse.hsx.core :as hsx]
            [logseq.shui.hooks :as hooks]
            [logseq.shui.popup.core :as shui-popup]
            [logseq.shui.util :as util]))

(def select (util/lsui-wrap "Select"))
(def select-group (util/lsui-wrap "SelectGroup"))
(def select-value (util/lsui-wrap "SelectValue"))
(def select-trigger (util/lsui-wrap "SelectTrigger"))
(def select-icon (util/lsui-wrap "SelectIcon"))
(def ^:private base-select-content (util/lsui-wrap "SelectContent"))
(def select-label (util/lsui-wrap "SelectLabel"))
(def select-item (util/lsui-wrap "SelectItem"))
(def select-separator (util/lsui-wrap "SelectSeparator"))
(def select-scroll-up-button (util/lsui-wrap "SelectScrollUpButton"))
(def select-scroll-down-button (util/lsui-wrap "SelectScrollDownButton"))

(defn- content-boundary
  "The popup boundary of the trigger that opened the select list `node`. The
  list is portaled to body; Radix links its trigger to it via `aria-controls`."
  [^js node]
  (shui-popup/popup-boundary
   (js/document.querySelector
    (str "[aria-controls=\"" (js/CSS.escape (.-id node)) "\"]"))))

(defn- with-boundary
  "Content props that keep the list inside `boundary`, unless the caller set
  its own collision boundary."
  [props boundary]
  (cond-> props
    (and boundary (not (contains? props :collision-boundary)))
    (assoc :collision-boundary boundary
           :collision-padding 8)))

(hsx/defc select-content
  "Like other popups, the list sizes, flips and shifts against the
  `[data-popup-boundary]` of its trigger (see `shui-popup/popup-boundary`)."
  [& args]
  (let [[props children] (if (map? (first args))
                           [(first args) (rest args)]
                           [{} args])
        [boundary set-boundary!] (hooks/use-state nil)
        *resize-observer (hooks/use-ref nil)
        ref (hooks/use-callback
             (fn [^js node]
               (some-> (hooks/deref *resize-observer) .disconnect)
               (hooks/set-ref! *resize-observer nil)
               (when node
                 (set-boundary! (content-boundary node))
                 ;; Radix decides whether to show the scroll buttons on
                 ;; scroll only; the list shrinks after that once the
                 ;; boundary arrives, so re-check whenever it resizes.
                 (when-let [viewport (.querySelector node "[data-radix-select-viewport]")]
                   (let [observer (js/ResizeObserver.
                                   #(.dispatchEvent viewport (js/Event. "scroll")))]
                     (.observe observer viewport)
                     (hooks/set-ref! *resize-observer observer)))))
             [])]
    (apply base-select-content
           (with-boundary (assoc props :ref ref) boundary)
           children)))
