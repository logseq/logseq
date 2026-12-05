(ns frontend.components.block.status-history
  (:require [frontend.components.icon :as icon-component]
            [frontend.context.i18n :refer [t]]
            [frontend.date :as date]
            [frontend.db.hooks :as db-hooks]
            [frontend.util.clock :as clock]
            [logseq.shui.hooks :as hooks]
            [logseq.shui.ui :as shui]
            [io.factorhouse.hsx.core :as hsx]))

(defn- history-scalar-label
  [property scalar-value]
  (if (and (number? scalar-value)
           (contains? #{:date :datetime} (:logseq.property/type property)))
    (date/int->local-time-2 scalar-value)
    (str scalar-value)))

(hsx/defc property-history-ref-value
  [value-uuid]
  (let [value (db-hooks/use-block value-uuid)]
    (when value
      [:div.flex.flex-row.gap-1.items-center
       (icon-component/get-node-icon-cp value {:size 14 :color? true})
       [:div (:block/title value)]])))

(hsx/defc property-history-row
  [{:keys [created-at status-uuid property-uuid value-uuid scalar-value]}]
  (let [property (:value (db-hooks/use-block-projection-snapshot property-uuid identity))]
    (when (or status-uuid property)
      [:div.flex.flex-row.gap-1.items-center.text-sm.justify-between
       [:div.flex.flex-row.gap-1.items-center
        (when property [:div (:block/title property)])
        (if-let [value (or status-uuid value-uuid)]
          (property-history-ref-value value)
          [:div (history-scalar-label property scalar-value)])]
       [:div (date/int->local-time-2 created-at)]])))

(hsx/defc status-history-cp
  [history]
  (let [[sort-desc? set-sort-desc!] (hooks/use-state true)
        status-only? (every? :status-uuid history)]
    [:div.p-2.text-muted-foreground.text-sm.max-h-96
     [:div.font-medium.mb-2.flex.flex-row.gap-2.items-center
      [:div (t (if status-only? :block/status-history :block/property-history))]
      (shui/button-ghost-icon (if sort-desc? :arrow-down :arrow-up)
                              {:title (t :block/sort-order)
                               :class "text-muted-foreground !h-4 !w-4"
                               :icon-props {:size 14}
                               :on-click #(set-sort-desc! (not sort-desc?))})]
     [:div.flex.flex-col.gap-1
      (for [item (if sort-desc? (reverse history) history)]
        ^{:key (str (:property-uuid item) "-" (or (:status-uuid item) (:value-uuid item))
                    "-" (:created-at item)
                    "-" (:scalar-value item))}
        (property-history-row item))]]))

(hsx/defc block-history-popup
  [block-uuid]
  (if-let [resource (db-hooks/use-resource [:block-task-time block-uuid])]
    (status-history-cp (:history resource))
    [:div.p-2.text-sm (t :ui/loading)]))

(hsx/defc block-history
  [{block-uuid :block/uuid summary :block.temp/history-summary}]
  (when-let [{:keys [latest-created-at non-status? elapsed-ms active-since]} summary]
    (let [active-ms (if active-since (- (js/Date.now) active-since) 0)
          seconds (quot (+ elapsed-ms active-ms) 1000)
          duration (when (pos? seconds)
                     (clock/seconds->days:hours:minutes:seconds seconds))
          show-timestamp? (or non-status? (nil? duration))]
      [:div.text-sm.time-spent.ml-1.flex.items-center.gap-1
       (shui/button
        (cond-> {:variant :ghost
                 :size :sm
                 :class "text-muted-foreground !py-0 !px-1 h-6 font-normal"
                 :on-click (fn [e]
                             (shui/popup-show! (.-target e)
                                               (fn [] (block-history-popup block-uuid))
                                               {:align :end}))}
          (not show-timestamp?)
          (assoc :title (t :block/task-duration)))
        (if show-timestamp?
          (date/int->local-time-2 latest-created-at)
          duration))
       (when (and non-status? duration)
         [:span.text-muted-foreground {:title (t :block/task-duration)} duration])])))
