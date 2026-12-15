(ns logseq.shui.select.core
  (:require [io.factorhouse.hsx.core :as hsx]
            [logseq.shui.hooks :as hooks]
            [logseq.shui.popup.core :as popup-core]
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

(hsx/defc select-content
  "Like other popups, the list sizes, flips and shifts against the
  `[data-popup-boundary]` of its trigger (see `popup-core/popup-boundary`)."
  [& args]
  (let [[props children] (if (map? (first args))
                           [(first args) (rest args)]
                           [{} args])
        [boundary set-boundary!] (hooks/use-state nil)
        ;; The list is portaled to body; Radix links its trigger to it via
        ;; `aria-controls`.
        ref (hooks/use-callback
             (fn [^js node]
               (when node
                 (set-boundary!
                  (popup-core/popup-boundary
                   (js/document.querySelector
                    (str "[aria-controls=\"" (js/CSS.escape (.-id node)) "\"]"))))))
             [])]
    (apply base-select-content
           (cond-> (assoc props :ref ref)
             (and boundary (not (contains? props :collision-boundary)))
             (assoc :collision-boundary boundary
                    :collision-padding 8))
           children)))
