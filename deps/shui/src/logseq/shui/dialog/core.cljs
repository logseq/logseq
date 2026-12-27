(ns logseq.shui.dialog.core
  (:require [io.factorhouse.hsx.core :as hsx]
            [logseq.shui.base.core :as base]
            [logseq.shui.form.core :as form]
            [logseq.shui.hooks :as hooks]
            [logseq.shui.popup.core :as shui-popup]
            [logseq.shui.util :as util]
            [medley.core :as medley]
            [promesa.core :as p]))

;; provider
(def dialog (util/lsui-wrap "Dialog"))
(def dialog-portal (util/lsui-wrap "DialogPortal"))
(def alert-dialog (util/lsui-wrap "AlertDialog"))
(def alert-dialog-portal (util/lsui-wrap "AlertDialogPortal"))

;; ui
(def dialog-overlay (util/lsui-wrap "DialogOverlay"))
(def dialog-close (util/lsui-wrap "DialogClose"))
(def dialog-trigger (util/lsui-wrap "DialogTrigger"))
(def dialog-content (util/lsui-wrap "DialogContent"))
(def dialog-header (util/lsui-wrap "DialogHeader"))
(def dialog-footer (util/lsui-wrap "DialogFooter"))
(def dialog-title (util/lsui-wrap "DialogTitle"))
(def dialog-description (util/lsui-wrap "DialogDescription"))
(def alert-dialog-overlay (util/lsui-wrap "AlertDialogOverlay"))
(def alert-dialog-trigger (util/lsui-wrap "AlertDialogTrigger"))
(def alert-dialog-content (util/lsui-wrap "AlertDialogContent"))
(def alert-dialog-header (util/lsui-wrap "AlertDialogHeader"))
(def alert-dialog-title (util/lsui-wrap "AlertDialogTitle"))
(def alert-dialog-description (util/lsui-wrap "AlertDialogDescription"))
(def alert-dialog-footer (util/lsui-wrap "AlertDialogFooter"))
(def alert-dialog-action (util/lsui-wrap "AlertDialogAction"))
(def alert-dialog-cancel (util/lsui-wrap "AlertDialogCancel"))

(defn interpret-vals
  [config ks & args]
  (reduce (fn [config k]
            (let [v (get config k)
                  v (if (fn? v) (apply v args) v)]
              (if (vector? v) (assoc config k (hsx/create-element v)) config)))
          config ks))

;; {:id :title :description :content :footer :open? :on-close ...}
(def ^:private *modals (atom []))
(def ^:private *id (atom 0))
(def ^:private gen-id #(reset! *id (inc @*id)))

(defn get-modal
  [id]
  (when id
    (some->> (medley/indexed @*modals)
             (filter #(= id (:id (second %)))) (first))))

(defn update-modal!
  [id ks val & {:keys [closing?]}]
  (when-let [[index config] (get-modal id)]
    (let [ks (if (coll? ks) ks [ks])
          config (if (nil? val)
                   (medley/dissoc-in config ks)
                   (assoc-in config ks val))]
      (swap! *modals assoc index config)
      (when (and (false? (:open? config))
                 (fn? (:on-close config))
                 (not closing?))
        ((:on-close config) id)))))

(defn upsert-modal!
  [config]
  (when-let [_id (:id config)]
    (swap! *modals conj config)))

(defn detach-modal!
  [id]
  (when-let [[index] (get-modal id)]
    (swap! *modals #(->> % (medley/remove-nth index) (vec)))))

(defn has-modal?
  []
  (some-> @*modals (last) :open?))

;; apis
(declare close!)

(defn open!
  [content-or-config & config']
  (let [config (if (map? content-or-config)
                 content-or-config
                 {:content content-or-config})
        content (:content config)
        id (gen-id)
        config (merge {:id id :open? true :close #(close! id)} config (first config'))
        config (cond-> config
                 (fn? content)
                 (assoc :content (content config)))]
    (upsert-modal! (assoc-in config [:content-props :onOpenAutoFocus]
                             #(.preventDefault %)))))

(defn alert!
  [content-or-config & config']
  (let [deferred (p/deferred)]
    (open! content-or-config
           (merge {:alert? :default :deferred deferred} (first config')))
    (p/promise deferred)))

(defn confirm!
  [content-or-config & config']
  (alert! content-or-config (assoc (first config') :alert? :confirm)))

(defn get-last-modal-id
  []
  (some-> (last @*modals) (:id)))

(defn opened-count
  "How many modals have been opened so far: each `open!` takes the next id."
  []
  @*id)

(defn escape-for?
  "Whether an Escape keydown is for the modal `id`: not one a popup consumed
  (that closes only the popup), and only while `id` is the topmost modal (an
  Escape for a confirm opened on top closes only the confirm)."
  [^js e id]
  (and (= (.-key e) "Escape")
       (not (shui-popup/escape-handled? e))
       (= id (get-last-modal-id))))

(defn get-first-modal-id
  []
  (some-> (first @*modals) (:id)))

(defn close!
  ([] (close! (get-last-modal-id)))
  ([id] (update-modal! id :open? false {:closing? true})))

(defn close-all! []
  (doseq [{:keys [id]} @*modals]
    (close! id)))

(defn- snapshot-content
  "Static copy of a modal's content as currently rendered, for the crossfade's
   exit layer. Rendering the old content element again would mount a fresh
   instance of it, which reloads its data and takes focus while fading out."
  [id]
  (when-let [^js el (js/document.querySelector
                     (str "[data-modal-content=\"" id "\"]"))]
    (let [node (.cloneNode el true)
          ;; the copy keeps form values but not scroll offsets
          scrolled (into []
                         (keep-indexed (fn [i ^js n]
                                         (let [top (.-scrollTop n)
                                               left (.-scrollLeft n)]
                                           (when-not (and (zero? top) (zero? left))
                                             [i top left]))))
                         (array-seq (.querySelectorAll el "*")))]
      (.removeAttribute node "data-modal-content")
      (.remove (.-classList node) "dialog-phase-enter")
      (.setAttribute node "inert" "")
      ;; While it fades, the copy must not answer id lookups meant for the
      ;; live content, nor load or play embedded media again.
      (doseq [^js n (array-seq (.querySelectorAll node "[id]"))]
        (.removeAttribute n "id"))
      (doseq [^js n (array-seq (.querySelectorAll node "iframe"))]
        (.removeAttribute n "srcdoc")
        (.setAttribute n "src" "about:blank"))
      (doseq [^js n (array-seq (.querySelectorAll node "video, audio"))]
        (.removeAttribute n "autoplay")
        (.setAttribute n "preload" "none"))
      {:node node :scrolled scrolled})))

(defn- attach-snapshot!
  [{:keys [^js node scrolled]} ^js layer]
  (when (and layer (not (.contains layer node)))
    (.appendChild layer node)
    (let [nodes (.querySelectorAll node "*")]
      (doseq [[i top left] scrolled
              :let [^js n (.item nodes i)]]
        (set! (.-scrollTop n) top)
        (set! (.-scrollLeft n) left)))))

(defn transition-to!
  "Replace a modal's content in-place with a crossfade animation.
   Keeps the dialog container, overlay, and position stable.
   Optionally merges new-opts into the modal config (e.g. :close-btn?, :content-props)."
  [id new-content & [new-opts]]
  (when-let [[index config] (get-modal id)]
    (let [snapshot (snapshot-content id)
          content (if (fn? new-content) (new-content config) new-content)
          new-config (merge config
                            (dissoc new-opts :id)
                            {:content content
                             :prev-snapshot snapshot
                             ;; keys the layers, so a new transition restarts both fades
                             :transition-n (inc (:transition-n config 0))
                             :transitioning? true})]
      (swap! *modals assoc index new-config))))

(defn clear-transition!
  "Remove transition state from a modal after crossfade completes."
  [id]
  (when-let [[index config] (get-modal id)]
    (swap! *modals assoc index (dissoc config :prev-snapshot :transitioning?))))

;; components
(hsx/defc modal-inner
  [config]
  (let [{:keys [id title description content footer on-open-change align open?
                auto-width? close-btn? root-props content-props
                prev-snapshot transition-n transitioning?]} config
        props (dissoc config
                      :id :title :description :content :footer :auto-width? :close-btn?
                      :close :align :on-open-change :open? :root-props :content-props
                      :prev-snapshot :transition-n :transitioning?)
        props (assoc-in props [:overlay-props :data-align] (name (or align :center)))]

    (hooks/use-effect!
     (fn []
       (when (false? open?)
         (detach-modal! id)))
     [open?])

    (dialog
     (merge root-props
            {:key (str "modal-" id)
             :open open?
             :on-open-change (fn [v]
                               (let [set-open! #(update-modal! id :open? %)]
                                 (if (fn? on-open-change)
                                   (on-open-change {:value v :set-open! set-open!})
                                   (set-open! v))))})
     (let [onPointerDownOutside (:onPointerDownOutside content-props)
           onEscapeKeyDown (:onEscapeKeyDown content-props)
           handle-key-escape! (fn [^js e]
                                (if (fn? onEscapeKeyDown)
                                  (onEscapeKeyDown e)
                                  ;; default handled by global Escape listener
                                  (.preventDefault e)))
           handle-pointer-down-outside! (fn [^js e]
                                          (when (fn? onPointerDownOutside)
                                            (onPointerDownOutside e))
                                          (when-not (some-> (.-target e) (.closest ".ui__dialog-overlay"))
                                            (.preventDefault e)))
           content-props (assoc content-props
                           :onEscapeKeyDown handle-key-escape!
                           :onPointerDownOutside handle-pointer-down-outside!)]
       (dialog-content
        (cond-> (merge props content-props)
          auto-width? (assoc :data-auto-width true)
          (false? close-btn?) (assoc :data-close-btn false)
          transitioning? (assoc :data-transitioning true))

        ;; nested title component is required for radix dialog content
        (dialog-title {:class (when (nil? title) "hidden")} title)
        (when description (dialog-description description))

        (when content
          [:div.ui__dialog-main-content
           {:class (when transitioning? "relative overflow-hidden")}
           (when (and transitioning? prev-snapshot)
             [:div {:key (str "exit-" transition-n)
                    :class "absolute inset-0 z-10 dialog-phase-exit pointer-events-none"
                    :ref #(attach-snapshot! prev-snapshot %)}])
           [:div {:key (str "content-" transition-n)
                  :data-modal-content (str id)
                  :class (cond-> "h-full"
                           transitioning? (str " dialog-phase-enter"))
                  ;; the enter fade outlasts the exit fade; ignore
                  ;; animationend bubbling up from the content
                  :on-animation-end (fn [^js e]
                                      (when (= (.-target e) (.-currentTarget e))
                                        (clear-transition! id)))}
            content]])

        (when footer
          (dialog-footer footer)))))))

(hsx/defc alert-inner
  [config]
  (let [{:keys [id title description content footer deferred open? ok-label]} config
        props (dissoc config :id :title :description :content :footer :deferred :open? :alert? :ok-label)
        ok-label (or ok-label "OK")]

    (hooks/use-effect!
     (fn []
       (when (false? open?)
         (let [timeout (js/setTimeout #(detach-modal! id) 128)]
           #(js/clearTimeout timeout))))
     [open?])

    (alert-dialog
     {:key (str "alert-" id)
      :open open?
      :on-open-change #(update-modal! id :open? %)}
     (alert-dialog-content props
                           (when (or title description)
                             (alert-dialog-header
                              {:class "ui__alert-dialog-header"}
                              (when title (alert-dialog-title title))
                              (when description (alert-dialog-description description))))

                           (when content
                             [:div.ui__alert-dialog-main-content content])

                           (alert-dialog-footer
                            {:class "ui__alert-dialog-footer"}
                            (if footer
                              footer
                              [:<>
                               (base/button
                                {:key "ok"
                                 :on-click #(do (close!) (p/resolve! deferred true))
                                 :size :sm} ok-label)]))))))

(hsx/defc confirm-inner
  [config]
  (let [{:keys [id deferred outside-cancel? data-reminder data-reminder-label
                cancel-label ok-label]} config
        reminder? (boolean (and id data-reminder))
        [ready?, set-ready!] (hooks/use-state (not reminder?))
        *ok-ref (hooks/use-ref nil)
        *reminder-ref (hooks/use-ref nil)
        cancel-label (or cancel-label "Cancel")
        ok-label (or ok-label "OK")]

    (hooks/use-effect!
     (fn []
       (when ready?
         (let [timeout (js/setTimeout
                        #(some-> (hooks/deref *ok-ref) (.focus)) 128)]
           #(js/clearTimeout timeout))))
     [ready?])

    (hooks/use-effect!
     (fn []
       (try
         (if-let [reminder-v (and reminder? (js/localStorage.getItem (str id)))]
           (if (< (- (js/Date.now) reminder-v) (* 1000 60 10))
             (do (detach-modal! id) (p/resolve! deferred true))
             (set-ready! true))
           (set-ready! true))
         (catch js/Error _e
           (set-ready! true))))
     [])

    (when ready?
      (alert-inner
       (assoc config
              :data-mode :confirm
              :overlay-props
              {:on-click #(when outside-cancel? (close!) (p/reject! deferred nil))}

              :footer
              [:<>
               [:span.flex.items-center.pt-1
                (when (and id data-reminder data-reminder-label)
                  [:label.flex.items-center.gap-1.text-sm
                   (form/checkbox {:ref *reminder-ref})
                   [:span.opacity-50 data-reminder-label]])]
               [:span.flex.gap-2
                (base/button
                 {:key "cancel"
                  :on-click #(do (close!) (p/reject! deferred false))
                  :variant :outline
                  :size :sm} cancel-label)
                (base/button
                 {:key "ok"
                  :ref *ok-ref
                  :on-click (fn []
                              (when-let [^js reminder (and id data-reminder (hooks/deref *reminder-ref))]
                                (when (= "checked" (.-state (.-dataset reminder)))
                                  (js/localStorage.setItem (str id) (js/Date.now))))
                              (close!)
                              (p/resolve! deferred true))
                  :size :sm} ok-label)]])))))

(hsx/defc install-modals
  []
  (let [[modals _set-modals!] (util/use-atom *modals)]
    (for [config modals
          :when (map? config)]
      (let [id (:id config)
            alert? (:alert? config)
            config (interpret-vals config
                     [:title :description :content :footer]
                     {:id id})]
        (case alert?
          :default
          (alert-inner config)
          :confirm
          (confirm-inner config)
          ;; modal
          (modal-inner config))))))
