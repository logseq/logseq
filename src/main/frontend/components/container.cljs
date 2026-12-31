(ns frontend.components.container
  (:require [cljs-drag-n-drop.core :as dnd]
            [clojure.string :as string]
            [dommy.core :as d]
            [frontend.components.block.selection :as block-selection]
            [frontend.components.content :as cp-content]
            [frontend.components.find-in-page :as find-in-page]
            [frontend.components.handbooks :as handbooks]
            [frontend.components.header :as header]
            [frontend.components.journal :as journal]
            [frontend.components.left-sidebar :as app-left-sidebar]
            [frontend.components.plugins :as plugins]
            [frontend.components.right-sidebar :as right-sidebar]
            [frontend.components.test-site-banner :as test-site-banner]
            [frontend.components.theme :as theme]
            [frontend.components.window-controls :as window-controls]
            [frontend.config :as config]
            [frontend.context.i18n :refer [interpolate-rich-text-node t]]
            [frontend.db.async :as db-async]
            [frontend.handler.common :as common-handler]
            [frontend.handler.editor :as editor-handler]
            [frontend.handler.editor.assets :as editor-assets]
            [frontend.handler.editor.format :as editor-format]
            [frontend.handler.route :as route-handler]
            [frontend.handler.user :as user-handler]
            [frontend.mobile.footer :as footer]
            [frontend.mobile.util :as mobile-util]
            [frontend.modules.shortcut.data-helper :as shortcut-dh]
            [frontend.rfx :as rfx]
            [frontend.state :as state]
            [frontend.ui :as ui]
            [frontend.util :as util]
            [frontend.version :refer [version]]
            [goog.dom :as gdom]
            [goog.object :as gobj]
            [logseq.common.version :as build-version]
            [logseq.shui.dialog.core :as shui-dialog]
            [logseq.shui.hooks :as hooks]
            [logseq.shui.popup.core :as shui-popup]
            [logseq.shui.toaster.core :as shui-toaster]
            [logseq.shui.ui :as shui]
            [medley.core :as medley]
            [promesa.core :as p]
            [reitit.frontend.easy :as rfe]
            [io.factorhouse.hsx.core :as hsx]))

(defn- focus-main-content-container-if-body!
  []
  (when-let [^js element (gdom/getElement "main-content-container")]
    (let [active-element (.-activeElement js/document)]
      (when (and (not (state/editing?))
                 (not (state/dialog-opened?))
                 (or (nil? active-element)
                     (identical? active-element (.-body js/document))))
        (.focus element #js {:preventScroll true})))))

(defn- schedule-main-content-focus! []
  (util/schedule focus-main-content-container-if-body!))

(hsx/defc main
  [{:keys [route-match margin-less-pages? route-name db-restoring? main-content]}]
  (let [left-sidebar-open? (rfx/use-sub [:ui/left-sidebar-open?])
        onboarding-and-home? (and (or (nil? (state/get-current-repo)) (config/demo-graph?))
                                  (not config/publishing?)
                                  (= :home route-name))
        margin-less-pages? (or (and (mobile-util/native-platform?) onboarding-and-home?) margin-less-pages?)]
    (hooks/use-effect!
     (fn []
       (let [element (gdom/getElement "main-content-container")]
         (when element
           (dnd/subscribe!
            element
            :upload-files
            {:drop (fn [event files]
                     ;; Block drops belong to their React handler. This native listener
                     ;; runs before React's delegated handler can stop propagation.
                     (when-not (some-> (.-target event) (.closest "[data-block-drop-target]"))
                       (when-let [id (state/get-edit-input-id)]
                         (let [format (get (state/get-edit-block) :block/format :markdown)]
                           (editor-assets/upload-asset! id files format editor-handler/*asset-uploading? true)))))})
           (common-handler/listen-to-scroll! element)
           (when margin-less-pages? ;; makes sure full screen pages displaying without scrollbar
             (set! (.. element -scrollTop) 0)))
         (schedule-main-content-focus!)
         (when element
           #(dnd/unsubscribe! element :upload-files))))
     [margin-less-pages?])
    [:div#main-container.cp__sidebar-main-layout.flex-1.flex
     {:class (util/classnames [{:is-left-sidebar-open left-sidebar-open?}])}

     ;; desktop left sidebar layout
     (app-left-sidebar/left-sidebar
      {:left-sidebar-open? left-sidebar-open?
       :route-match route-match})

     [:div#main-content-container.scrollbar-spacing.w-full.flex.justify-center.flex-row.outline-none.relative

      {:tabIndex "-1"
       :data-is-margin-less-pages margin-less-pages?}

      [:div.cp__sidebar-main-content
       {:data-is-margin-less-pages margin-less-pages?
        :data-is-full-width (or margin-less-pages?
                                (contains? #{:all-files :all-pages :my-publishing} route-name))}

       (footer/footer)

       (cond
         db-restoring?
         (if config/publishing?
           [:div.space-y-2
            (shui/skeleton {:class "h-8 w-1/3 mb-8 bg-gray-400"})
            (shui/skeleton {:class "h-6 w-full bg-gray-400"})
            (shui/skeleton {:class "h-6 w-full bg-gray-400"})]
           [:div.space-y-2
            (shui/skeleton {:class "h-8 w-1/3 mb-8"})
            (shui/skeleton {:class "h-6 w-full"})
            (shui/skeleton {:class "h-6 w-full"})])

         :else
         [:div
          {:class (if (or onboarding-and-home? margin-less-pages?) "" (util/hiccup->class "mx-auto.pb-24"))
           :style {:margin-bottom (cond
                                    margin-less-pages? 0
                                    onboarding-and-home? 0
                                    :else 120)}}
          main-content])]]]))

(defonce sidebar-inited? (atom false))

(defn home-redirect-target
  "Home-route start page. Prefer :default-home; publishing with no journals
  falls back to all-pages."
  [{:keys [default-home current-route route-has-p? publishing? latest-journals]}]
  (cond
    (and default-home
         (= :home current-route)
         (not route-has-p?)
         (:page default-home))
    [:page (:page default-home)]

    (and publishing?
         (not default-home)
         (some? latest-journals)
         (empty? latest-journals))
    [:route :all-pages]))

(hsx/defc main-content
  []
  (let [default-home (app-left-sidebar/use-default-home-if-valid)
        current-repo (rfx/use-sub [:git/current-repo])
        [latest-journals set-latest-journals!] (hooks/use-state nil)
        redirect-target (home-redirect-target
                         {:default-home default-home
                          :current-route (state/get-current-route)
                          :route-has-p? (state/route-has-p?)
                          :publishing? config/publishing?
                          :latest-journals latest-journals})]
       (hooks/use-effect!
        (fn []
          (if (and config/publishing? current-repo (not default-home))
            (p/let [journals (db-async/<get-latest-journals current-repo 1)]
              (set-latest-journals! journals))
            (set-latest-journals! nil))
          nil)
        [current-repo default-home])
       (hooks/use-effect!
	   (fn []
	     (when-not @sidebar-inited?
	       (let [sidebar (:sidebar default-home)
	             sidebar (if (string? sidebar) [sidebar] sidebar)]
	         (when-let [pages (->> (seq sidebar)
	                               (remove string/blank?))]
	           (p/let [page-items
	                   (p/all
	                    (mapv (fn [page]
	                            (let [page (util/safe-page-name-sanity-lc page)
	                                  block-type (if (= page "contents") :contents :page)]
	                              (p/let [page-entity (db-async/<get-block current-repo page {:children? false})]
	                                {:db-id (or (:db/id page-entity)
	                                            (when (= page "contents") "contents"))
	                                 :block-type block-type})))
	                          pages))]
	             (doseq [{:keys [db-id block-type]} page-items]
	               (state/sidebar-add-block! current-repo db-id block-type))
	             (reset! sidebar-inited? true))))))
        [current-repo default-home])
       (hooks/use-effect!
        (fn []
          (case (first redirect-target)
            :page (route-handler/redirect-to-page! (second redirect-target))
            :route (route-handler/redirect! {:to (second redirect-target)})
            nil))
        [redirect-target])
       [:div
        (when-not redirect-target
          (journal/all-journals))]))

(defn- hide-context-menu-and-clear-selection
  [e & {:keys [esc?]}]
  (state/hide-custom-context-menu!)
  (when-not (or (gobj/get e "shiftKey")
                (util/meta-key? e)
                (state/get-edit-input-id)
                (some-> (.-target e) util/input?)
                (= (shui-dialog/get-last-dialog-id) :property-dialog)
                (some-> (.-target e) (.closest ".ls-block"))
                (some-> (.-target e) (.closest "[data-keep-selection]")))
    (if (and esc? (editor-handler/popup-exists? :selection-action-bar))
      (state/pub-event! [:editor/hide-action-bar])
      (editor-handler/clear-selection!))))

(hsx/defc render-custom-context-menu
  [links position]
  (let [ref (hooks/use-ref nil)]
    (hooks/use-effect!
     #(let [el (hooks/deref ref)
            {:keys [x y]} (util/calc-delta-rect-offset el js/document.documentElement)]
        (set! (.. el -style -transform)
              (str "translate3d(" (if (neg? x) x 0) "px," (if (neg? y) (- y 10) 0) "px" ",0)"))))
    [:<>
     [:div.menu-backdrop {:on-pointer-down (fn [e] (hide-context-menu-and-clear-selection e))}]
     [:div#custom-context-menu
      {:ref ref
       :style {:z-index 999
               :left (str (first position) "px")
               :top (str (second position) "px")}} links]]))

(hsx/defc custom-context-menu
  []
  (let [show? (rfx/use-sub [:custom-context-menu/show?])
        links (rfx/use-sub [:custom-context-menu/links])
        position (rfx/use-sub [:custom-context-menu/position])]
    (when (and show? links position)
      (render-custom-context-menu links position))))

(hsx/defc new-block-mode
  []
  (when (rfx/use-sub [:document/mode?])
    (ui/tooltip
     [:a.block.px-1.text-sm.font-medium.bg-base-2.rounded-md.mx-2
      {:on-click state/toggle-document-mode!}
      "D"]
     [:div.p-2
      [:p.mb-2 [:b (t :editor.document-mode/title)]]
      [:ul
       [:li
        [:p.inline-block.mr-1
         (interpolate-rich-text-node
          (t :editor.document-mode/new-block-hint)
          [[:div.inline-block.mr-1 (ui/render-keyboard-shortcut (shortcut-dh/gen-shortcut-seq :editor/new-line)
                                                                :shortcut-id :editor/new-line)]])]
        [:li
         [:p.inline-block.mr-1
          (interpolate-rich-text-node
           (t :editor.document-mode/toggle-desc)
           [[:div.inline-block.mr-1
             (ui/render-keyboard-shortcut (shortcut-dh/gen-shortcut-seq :ui/toggle-document-mode)
                                          :shortcut-id :ui/toggle-document-mode)]])]]]]])))

(def help-menu-items
  [{:title (t :help/handbook) :icon "book-2" :on-click #(handbooks/toggle-handbooks)}
   {:title (t :help.shortcuts/label) :icon "command" :on-click #(state/sidebar-add-block! (state/get-current-repo) "shortcut-settings" :shortcut-settings)}
   {:title (t :help/docs) :icon "help" :href "https://docs.logseq.com/"}
   :hr
   {:title (t :help/bug) :icon "bug" :on-click #(rfe/push-state :bug-report)}
   {:title (t :help/feature) :icon "git-pull-request" :href "https://discuss.logseq.com/c/feedback/feature-requests/"}
   {:title (t :help/submit-feedback) :icon "messages" :href "https://discuss.logseq.com/c/feedback/13"}
   :hr
   {:title (t :help/ask-community) :icon "brand-discord" :href "https://discord.com/invite/KpN4eHY"}
   {:title (t :help/support-forum) :icon "message" :href "https://discuss.logseq.com/"}
   :hr
   {:title (t :help/release-notes) :icon "asterisk" :href "https://docs.logseq.com/#/page/changelog"}])

(hsx/defc help-menu-popup
  []
  (hooks/use-effect!
   (fn []
     (state/set-state! :ui/handbooks-open? false))
   [])

  (hooks/use-effect!
   (fn []
     (let [h (fn [^js e]
               (when-not (some-> (.-target e)
                                  (.closest ".cp__sidebar-help-btn, .cp__sidebar-help-menu-popup"))
                 (state/set-state! :ui/help-open? false)))]
       (.addEventListener js/document.body "click" h)
       #(.removeEventListener js/document.body "click" h)))
   [])

  [:div.cp__sidebar-help-menu-popup
   [:div.list-wrap
    (for [[idx {:keys [title icon href on-click] :as item}] (medley/indexed help-menu-items)]
      (case item
        :hr
        [:hr {:class "!my-2"
              :key idx}]

        ;; default
        [:a.it.flex.items-center.px-4.py-1.select-none
         {:key title
          :on-click (fn []
                      (cond
                        (fn? on-click) (on-click)
                        (string? href) (util/open-url href))
                      (state/set-state! :ui/help-open? false))}
         [:span.flex.items-center.pr-2.opacity-40 (ui/icon icon {:size 20})]
         [:strong.font-normal title]]))]
   [:div.ft.pl-11.pb-3.flex.flex-col.gap-1
    [:span.opacity.text-xs.opacity-30 "Logseq " version]
    (when-let [revision (not-empty (build-version/revision))]
      [:span.opacity.text-xs.opacity-30 (t :help/revision revision)])]])

(hsx/defc help-button
  []
  (let [help-open? (rfx/use-sub [:ui/help-open?])
        handbooks-open? (rfx/use-sub [:ui/handbooks-open?])]
    [:<>
     [:div.cp__sidebar-help-btn
      (ui/tooltip
       [:div.inner
        {:on-click (fn [e]
                     (util/stop-propagation e)
                     (state/toggle! :ui/help-open?))}
        [:svg.scale-125 {:stroke "currentColor", :fill "none", :stroke-linejoin "round", :width "24", :view-box "0 0 24 24", :xmlns "http://www.w3.org/2000/svg", :stroke-linecap "round", :stroke-width "2", :class "icon icon-tabler icon-tabler-help-small", :height "24"}
         [:path {:stroke "none", :d "M0 0h24v24H0z", :fill "none"}]
         [:path {:d "M12 16v.01"}]
         [:path {:d "M12 13a2 2 0 0 0 .914 -3.782a1.98 1.98 0 0 0 -2.414 .483"}]]]
       (t :help.shortcuts/desc)
       {:root-props {:delay-duration 100}})]

     (when help-open?
       (help-menu-popup))

     (when handbooks-open?
       (handbooks/handbooks-popup))]))

(defn- context-menu-click-should-hide?
  [target]
  (let [menu-item (some-> target (.closest "[role='menuitem']"))
        submenu-trigger? (= "menu" (some-> menu-item (.getAttribute "aria-haspopup")))]
    (boolean
     (and target
          (not (util/input? target))
          menu-item
          (not submenu-trigger?)))))

(hsx/defc app-context-menu-observer
  []
  (hooks/use-effect!
   (fn []
     (let [handler
           (fn [^js e]
             (let [target (gobj/get e "target")
                   block-el (.closest target ".bullet-container[blockid]")
                   ;; A row rendered through :block/link carries the linked block's
                   ;; uuid as `blockid` and the linking block's own uuid as
                   ;; `originalblockid`. Block-level context menu actions must act on
                   ;; the linking block, otherwise they operate on the embed target.
                   ls-block-el (some-> target (.closest ".ls-block"))
                   block-id (or (some-> ls-block-el (.getAttribute "originalblockid"))
                                (some-> block-el (.getAttribute "blockid")))
                   {:keys [block block-ref]} (state/get-state :block-ref/context)
                   {:keys [page page-entity]} (state/get-state :page-title/context)
                   show!
                   (fn [content & {:as option}]
                     (shui/popup-show! e
                                       (fn [{:keys [id]}]
                                         [:div {:on-click (fn [^js e]
                                                            (when-let [target (.-target e)]
                                                              (when (context-menu-click-should-hide? target)
                                                                (shui/popup-hide! id))))
                                                :data-keep-selection true}
                                          (if (fn? content)
                                            (content {:id id})
                                            content)])
                                       (merge
                                        {:on-before-hide state/dom-clear-selection!
                                         :on-after-hide state/state-clear-selection!
                                         :content-props {:class "w-[280px] ls-context-menu-content"}
                                         :as-dropdown? true}
                                        option)))

                   handled
                   (cond
                     (and page (not block-id))
                     (do
                       (show! (fn [{:keys [id]}]
                                (cp-content/page-title-custom-context-menu-content page-entity id)))
                       (state/set-state! :page-title/context nil))

                     block-ref
                     (do
                       (show! (cp-content/block-ref-custom-context-menu-content block block-ref))
                       (state/set-state! :block-ref/context nil))

                     ;; block selection
                     (and (state/selection?) (not (d/has-class? target "bullet")))
                     (let [selection-blocks (state/get-selection-blocks)]
                       (if (= 1 (count selection-blocks))
                         (let [selected-block (first selection-blocks)
                               property-default-value? (when selected-block
                                                         (= "true" (d/attr selected-block "data-is-property-default-value")))]
                           (when-let [sel-block-id (some-> selected-block
                                                           (.getAttribute "blockid")
                                                           (parse-uuid))]
                             (p/do!
                              (db-async/<get-block (state/get-current-repo) sel-block-id {:children? false})
                              (show! (cp-content/block-context-menu-content
                                      target sel-block-id property-default-value?)))))
                         (show! (cp-content/custom-context-menu-content)
                                {:id :blocks-selection-context-menu})))

                     ;; block bullet
                     (and block-id (parse-uuid block-id))
                     (let [block (.closest target ".ls-block")
                           property-default-value? (when block
                                                     (= "true" (d/attr block "data-is-property-default-value")))]
                       (when block
                         (state/clear-selection!)
                         (state/conj-selection-block! block :down))
                       (p/do!
                        (db-async/<get-block (state/get-current-repo) (uuid block-id) {:children? false})
                        (show! (cp-content/block-context-menu-content target (uuid block-id) property-default-value?))))

                     :else
                     false)]
               (when (not (false? handled))
                 (util/stop e))))]
       (.addEventListener js/window "contextmenu" handler)
       #(.removeEventListener js/window "contextmenu" handler)))
   [])
  nil)

(defn- skip-selection-action-bar-target?
  [target]
  (when target
    (or (.closest target ".block-control-wrap")
        (.closest target "button")
        (.closest target "input")
        (.closest target "textarea")
        (.closest target "a"))))

(defn- maybe-show-selection-action-bar!
  [target]
  (when-not (skip-selection-action-bar-target? target)
    (editor-handler/show-action-bar!)))

(defn- show-selection-action-bar-for-pointer!
  [button target]
  (when (zero? button)
    (maybe-show-selection-action-bar! target)))

(defn- on-mouse-up
  [e]
  (show-selection-action-bar-for-pointer! (.-button e) (.-target e)))

(defn- on-pointer-up
  [e]
  (block-selection/clear-pointer-down!)
  (let [button (.-button e)
        target (.-target e)]
    (js/setTimeout #(show-selection-action-bar-for-pointer! button target)
                   0)))

(hsx/defc ^:large-vars/cleanup-todo root-container
  [route-match main-content']
  (let [current-repo (rfx/use-sub [:git/current-repo])
        theme (rfx/use-sub [:ui/theme])
        accent-color (some-> (rfx/use-sub [:ui/radix-color]) (name))
        editor-font (rfx/use-sub [:ui/editor-font])
        system-theme? (rfx/use-sub [:ui/system-theme?])
        light? (= "light" theme)
        sidebar-open? (rfx/use-sub [:ui/sidebar-open?])
        settings-open? (rfx/use-sub [:ui/settings-open?])
        left-sidebar-open? (rfx/use-sub [:ui/left-sidebar-open?])
        wide-mode? (rfx/use-sub [:ui/wide-mode?])
        ls-block-hl-colored? (rfx/use-sub [:pdf/block-highlight-colored?])
        right-sidebar-blocks (state/use-right-sidebar-blocks)
        route-name (get-in route-match [:data :name])
        margin-less-pages? (boolean (#{:graph} route-name))
        db-restoring? (rfx/use-sub [:db/restoring?])
        page? (= :page route-name)
        home? (= :home route-name)
        user-cfgs (rfx/use-sub [:electron/user-cfgs])
        desktop-env (rfx/use-sub [:electron/desktop-env])
        csd-rounding-mode (rfx/use-sub [:electron/csd-rounding-mode])
        native-titlebar? (:window/native-titlebar? user-cfgs)
        platform-style (when (util/electron?) (state/platform-style user-cfgs desktop-env))
        fullscreen? (rfx/use-sub [:electron/window-fullscreen?])
        window-controls? (and (util/electron?) (not util/mac?) (not native-titlebar?))
        button-layout (window-controls/resolve-button-layout
                       {:platform-style platform-style
                        :desktop-env desktop-env})
        control-widths (window-controls/controls-widths
                        {:window-controls? window-controls?
                         :platform-style platform-style
                         :fullscreen? fullscreen?
                         :button-layout button-layout})
        edit? (state/editing?)
        default-home (app-left-sidebar/use-default-home-if-valid)
        logged? (user-handler/logged-in?)
        fold-button-on-right? (state/use-enable-fold-button-right?)
        show-action-bar? (rfx/use-sub [:mobile/show-action-bar?])
        preferred-language (rfx/use-sub [:preferred-language])
        uploading? (rfx/use-sub [:rtc/uploading?])]
    (hooks/use-effect!
     (fn []
       (let [keydown-handler (fn [e]
                               (cond
                                 (= 27 (.-keyCode e))
                                 (if (and (state/dialog-opened?)
                                          (not
                                           (and
                                            ;; FIXME: this does not work on CI tests
                                            util/node-test?
                                            (state/editing?))))
                                   (state/close-dialog!)
                                   (hide-context-menu-and-clear-selection e {:esc? true})))
                               (state/set-ui-last-key-code! (.-key e)))
             keyup-handler (fn [_e]
                             (state/set-state! :editor/latest-shortcut nil))]
         (.addEventListener js/window "pointerdown" hide-context-menu-and-clear-selection)
         (.addEventListener js/window "pointerup" on-pointer-up)
         (.addEventListener js/window "pointercancel" block-selection/clear-pointer-down!)
         (.addEventListener js/window "blur" block-selection/clear-pointer-down!)
         (.addEventListener js/window "keydown" keydown-handler)
         (.addEventListener js/window "keyup" keyup-handler)
         #(do
            (.removeEventListener js/window "pointerdown" hide-context-menu-and-clear-selection)
            (.removeEventListener js/window "pointerup" on-pointer-up)
            (.removeEventListener js/window "pointercancel" block-selection/clear-pointer-down!)
            (.removeEventListener js/window "blur" block-selection/clear-pointer-down!)
            (.removeEventListener js/window "keydown" keydown-handler)
            (.removeEventListener js/window "keyup" keyup-handler))))
     [])
    (hooks/use-effect!
     (fn []
       (let [^js style (.-style js/document.documentElement)]
         (if window-controls?
           (do
             (.setProperty style "--ls-window-controls-left-width" (str (:left control-widths) "px"))
             (.setProperty style "--ls-window-controls-right-width" (str (:right control-widths) "px")))
           (do
             (.removeProperty style "--ls-window-controls-left-width")
             (.removeProperty style "--ls-window-controls-right-width"))))
       nil)
     [window-controls? (:left control-widths) (:right control-widths)])
    (theme/container
     {:t t
      :theme theme
      :accent-color accent-color
      :editor-font editor-font
      :route route-match
      :current-repo current-repo
      :edit? edit?

      :db-restoring? db-restoring?
      :sidebar-open? sidebar-open?
      :settings-open? settings-open?
      :sidebar-blocks-len (count right-sidebar-blocks)
      :system-theme? system-theme?
      :preferred-language preferred-language
      :platform-style platform-style
      :native-titlebar? native-titlebar?
      :csd-rounding-mode csd-rounding-mode
      :desktop-env desktop-env
      :on-click (fn [e]
                  (editor-format/unhighlight-blocks!)
                  (util/fix-open-external-with-shift! e))}

     [:main.theme-container-inner#app-container-wrapper
      {:class (util/classnames
               [{:ls-left-sidebar-open left-sidebar-open?
                 :ls-right-sidebar-open sidebar-open?
                 :ls-wide-mode wide-mode?
                 :ls-window-controls window-controls?
                 :ls-window-controls-left (pos? (:left control-widths))
                 :ls-window-controls-right (pos? (:right control-widths))
                 :ls-fold-button-on-right fold-button-on-right?
                 :ls-hl-colored ls-block-hl-colored?}])
       :on-pointer-up (fn []
                        (when-let [container (gdom/getElement "app-container-wrapper")]
                          (d/remove-class! container "blocks-selection-mode")
                          (when (and (> (count (state/get-selection-blocks)) 1)
                                     (not (util/input? js/document.activeElement)))
                            (util/clear-selection!)))
                        (schedule-main-content-focus!))}

      [:button#skip-to-main
       {:on-click #(ui/focus-element (ui/main-node))
        :on-key-up (fn [e]
                     (when (= "Enter" (.-key e))
                       (ui/focus-element (ui/main-node))))}
       (t :nav/skip-to-main-content)]
      [:div.#app-container
       {:on-mouse-up on-mouse-up}
       [:div#left-container
        {:class (if sidebar-open? "overflow-hidden" "w-full")}
        (header/header {:light? light?
                        :current-repo current-repo
                        :logged? logged?
                        :page? page?
                        :route-match route-match
                        :default-home default-home
                        :new-block-mode new-block-mode})
        (test-site-banner/banner)
        (when (util/electron?)
          (find-in-page/search))

        (if uploading?
          [:div.flex.items-center.justify-center.full-height-without-header
           (ui/loading (t :sync/creating-remote-graph))]
          (main {:route-match route-match
                 :margin-less-pages? margin-less-pages?
                 :logged? logged?
                 :home? home?
                 :route-name route-name
                 :light? light?
                 :db-restoring? db-restoring?
                 :main-content main-content'
                 :show-action-bar? show-action-bar?}))]

       (when window-controls?
         (window-controls/container
          {:platform-style platform-style
           :button-layout button-layout
           :window-control-icons (:window-control-icons desktop-env)}))

       (right-sidebar/sidebar)

       [:div#app-single-container]]

      (shui-toaster/install-toaster)
      (shui-dialog/install-dialogs)
      (shui-popup/install-popups)

      (custom-context-menu)
      (plugins/custom-js-installer
       {:t t
        :current-repo current-repo
        :db-restoring? db-restoring?})
      (app-context-menu-observer)

      [:a#download.hidden]
      [:a#download-as-edn-v2.hidden]
      [:a#download-as-json-v2.hidden]
      [:a#download-as-transit-debug.hidden]
      [:a#download-as-sqlite-db.hidden]
      [:a#download-as-db-edn.hidden]
      [:a#download-as-roam-json.hidden]
      [:a#download-as-html.hidden]
      [:a#download-as-zip.hidden]
      [:a#export-as-markdown.hidden]
      [:a#export-as-opml.hidden]
      [:a#convert-markdown-to-unordered-list-or-heading.hidden]
      (when (and (not config/mobile?)
                 (not config/publishing?))
        (help-button))])))
