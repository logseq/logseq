(ns frontend.components.property
  "Block properties management."
  (:require [clojure.set :as set]
            [clojure.string :as string]
            [cljs-bean.core :as bean]
            [dommy.core :as dom]
            [frontend.components.dnd :as dnd]
            [frontend.components.icon :as icon-component]
            [frontend.components.property.config :as property-config]
            [frontend.components.property.value :as pv]
            [frontend.components.select :as select]
            [frontend.components.svg :as svg]
            [frontend.config :as config]
            [frontend.context.i18n :refer [interpolate-rich-text-node t]]
            [frontend.db :as db]
            [frontend.db.async :as db-async]
            [frontend.db.model :as db-model]
            [frontend.handler.db-based.property :as db-property-handler]
            [frontend.handler.notification :as notification]
            [frontend.handler.plugin :as plugin-handler]
            [frontend.handler.property :as property-handler]
            [frontend.handler.route :as route-handler]
            [frontend.modules.shortcut.core :as shortcut]
            [frontend.state :as state]
            [frontend.ui :as ui]
            [frontend.util :as util]
            [logseq.api.block :as api-block]
            [logseq.db :as ldb]
            [logseq.db.common.order :as db-order]
            [logseq.db.frontend.entity-util :as entity-util]
            [logseq.db.frontend.property :as db-property]
            [logseq.db.frontend.property.type :as db-property-type]
            [logseq.outliner.core :as outliner-core]
            [logseq.outliner.property :as outliner-property]
            [logseq.shui.hooks :as hooks]
            [logseq.shui.popup.core :as shui-popup]
            [logseq.shui.ui :as shui]
            [promesa.core :as p]
            [io.factorhouse.hsx.core :as hsx]))

(defn- <add-property-from-dropdown
  "Adds an existing or new property from dropdown. Used from a block or page context."
  [entity id-or-name* schema {:keys [class-schema? block-uuid defer-class-add?]}]
  (p/let [repo (state/get-current-repo)
          id-or-name (or block-uuid id-or-name*)
          ;; Both conditions necessary so that a class can add its own page
          ;; properties. A new property joins the class once its toolbar
          ;; closes (`defer-class-add?`).
          add-class-property? (and (ldb/class? entity) class-schema? (not defer-class-add?))
          property (db-async/<get-block repo id-or-name {:children? false})
          property? (ldb/property? property)
          property-title (or (:block/title property) id-or-name)]
    ;; existing property selected or entered
    (if property?
      (do
        (when (and (not (ldb/public-built-in-property? property))
                   (ldb/built-in? property))
          (notification/show! (t :property/private-built-in-not-usable) :error))
        property)
      ;; new property entered or converting page to property
      (if (db-property/valid-property-name? property-title)
        (p/let [opts (cond-> {:property-name property-title}
                       (and (not property?) (ldb/internal-page? property))
                       (assoc :properties {:db/id (:db/id property)}))
                result (db-property-handler/upsert-property! nil schema opts)
                property (db/entity (:db/id result))
                _ (when add-class-property?
                    (pv/<add-property! entity (:db/ident property) "" {:class-schema? class-schema? :exit-edit? false}))]
          property)
        (notification/show! (t :property.validation/invalid-name) :error)))))

(defn- enable-block-properties-renderers?
  [{:keys [sidebar? sidebar-properties?]} class?]
  (and config/lsp-enabled?
       (not class?)
       (not sidebar?)
       (not sidebar-properties?)))

(defn- prefer-exact-property-title-match
  [results input]
  (if (string/blank? input)
    results
    (let [exact-title? (fn [item]
                         (= (some-> (:block/title item) string/lower-case)
                            (string/lower-case input)))]
      (sort-by (fn [item] (if (exact-title? item) 0 1)) results))))

(defn new-property-next-step
  "What adding a new property does once its type is chosen:

   - :choose-tag   a node property picks the tag its values are filtered by
                   first; on a tag, it joins the tag once that is done
   - :done         a tag's property: nothing more to choose, it joins the tag
                   as the toolbar closes
   - :none         batch editing: the values come later
   - :add-checkbox a checkbox is added with its default value
   - :edit-block   text or a URL gets a block to type its value in
   - :pick-value   anything else picks its value"
  [property-type {:keys [class-property? batch? closed-values?]}]
  (cond
    (= property-type :node) :choose-tag
    class-property? :done
    batch? :none
    (= property-type :checkbox) :add-checkbox
    (and (contains? #{:default :url} property-type) (not closed-values?)) :edit-block
    :else :pick-value))

(defn- property-type-option-label
  [property-type]
  (let [[icon extension?] (property-config/property-type-option-icon property-type)]
    [:span.ls-property-type-label
     (ui/icon icon {:size 16 :extension? extension? :class "ls-property-type-icon"})
     (property-config/property-type-label property-type)]))

(defn- use-toolbar-list-boundary
  "For a list opened from a new property's toolbar: `[boundary ref]`, the
   `[data-popup-boundary]` (a dialog's body, see `shui-popup/popup-boundary`)
   of the element given `ref`, which the list stays inside. There it opens
   below the toolbar, as the Add property combobox does, sized to the room
   left (`:avoid-collisions` false): flipped above, it would lie over the
   dialog's own content, its title and the rows above."
  []
  (let [[boundary set-boundary!] (hooks/use-state nil)
        ref (hooks/use-callback
             (fn [^js node]
               (when node (set-boundary! (shui-popup/popup-boundary node))))
             [])]
    [boundary ref]))

(defn- add-pending-class-property!
  "Joins a tag's new `property` to the tag `block`, as its toolbar closes
   (`property-input`), or as it is created should the toolbar have closed
   first."
  [block property]
  (when-let [ident (:db/ident property)]
    (pv/<add-property! block ident "" {:class-schema? true :exit-edit? false})))

(defn- close-pending-class-property!
  "As a tag's new property's toolbar closes (Esc, a click outside, the dialog
   closing, a route change): joins the property it set up to the tag, or,
   while that is still being created, has it join once it is
   (`property-type-select`). `*pending`: see `property-input`."
  [*pending block]
  (let [pending @*pending]
    (cond
      (= ::creating pending) (reset! *pending ::closed)
      (and pending (not (keyword? pending))) (do (reset! *pending nil)
                                                 (add-pending-class-property! block pending)))))

(hsx/defc property-type-select
  "The type select on a new property's toolbar: each type with its icon and a
   line on what it holds. Choosing one creates the property."
  [property {:keys [*property *property-name *property-schema built-in? disabled?
                    show-type-change-hints? block *show-new-property-config?
                    *show-class-select? *pending-class-property
                    default-open? class-schema? chosen-type]
             :as opts}]
  (shortcut/use-disable-all-shortcuts!)
  (let [[boundary trigger-ref] (use-toolbar-list-boundary)
        property-name (or (and *property-name @*property-name) (db-property/built-in-display-title property t))
        property-schema (or (and *property-schema @*property-schema)
                            (select-keys property [:logseq.property/type]))
        schema-types (concat db-property-type/user-built-in-property-types
                             (when built-in?
                               db-property-type/internal-built-in-property-types))]
    [:div {:class "flex items-center"}
     (shui/select
      {:default-open (boolean default-open?)
       :disabled disabled?
       ;; Shows the type once chosen, while the property is created.
       :value (or (some-> chosen-type name) "")
       :on-value-change
       (fn [v]
         (let [type (keyword (string/lower-case v))
               update-schema-fn #(assoc % :logseq.property/type type)
               _ (when *property-schema
                   (swap! *property-schema update-schema-fn))
               schema (or (and *property-schema @*property-schema)
                          (update-schema-fn property-schema))
               class-property? (and (ldb/class? block) class-schema?)
               step (new-property-next-step type {:class-property? class-property?
                                                  :batch? (pv/batch-operation?)})
               ;; A tag's property joins the tag once the toolbar has
               ;; closed (`property-input`), so the row's still copy of it
               ;; holds the band until the property lands there.
               defer-class-add? class-property?]
           (when *show-new-property-config?
             (reset! *show-new-property-config? :adding-property))
           (when defer-class-add? (reset! *pending-class-property ::creating))
           (p/let [property' (when block (<add-property-from-dropdown block property-name schema
                                                                      (assoc opts :defer-class-add? defer-class-add?)))
                   property (or property' property)
                   ;; The toolbar closed while the property was created: it
                   ;; joins the tag here instead, and there is no toolbar
                   ;; left to go on with.
                   closed? (and defer-class-add? (= ::closed @*pending-class-property))]
             (when *property (reset! *property property))
             (when defer-class-add?
               (reset! *pending-class-property (when-not closed? property)))
             (p/do!
              ;; Done: the toolbar keeps the chosen type until it closes.
              (when (and *show-new-property-config? (not= step :done))
                (reset! *show-new-property-config? false))
              (when (and (= step :choose-tag) (not closed?)) (reset! *show-class-select? true))
              (db-property-handler/upsert-property!
               (:db/ident property)
               schema
               {})
              (if closed?
                (add-pending-class-property! block property)
                (case step
                  :done
                  ;; Unless it closed meanwhile, the property joining the tag
                  ;; as it did (`close-pending-class-property!`).
                  (when (identical? property @*pending-class-property)
                    (shui/popup-hide!))

                  :add-checkbox
                  (p/do!
                   (ui/hide-popups-until-preview-popup!)
                   (let [value (if-some [value (:logseq.property/scalar-default-value property)]
                                 value
                                 false)]
                     (pv/<add-property! block (:db/ident property) value {:exit-edit? true})))

                  :edit-block
                  (pv/<create-new-block! block property "" {:batch-op? true})

                  nil))))))}
      (shui/select-trigger
       {:ref trigger-ref
        :class "ls-property-toolbar-select"}
       (shui/select-value
        {:placeholder (t :property/select-type-placeholder)}
        (some-> chosen-type property-type-option-label))
       (shui/select-icon
        (ui/icon "selector" {:size 14})))
      (shui/select-content
       (cond-> {:class "ls-property-type-options"}
         boundary (assoc :avoid-collisions false))
       (shui/select-group
        (for [type schema-types]
          (let [label (property-config/property-type-label type)
                [icon extension?] (property-config/property-type-option-icon type)]
            (shui/select-item {:key (name type)
                               :value type
                               :text-value label
                               :on-key-down (fn [e]
                                              (when (= "Enter" (.-key e))
                                                (util/stop-propagation e)))}
                              [:span.ls-property-type-option
                               (ui/icon icon {:size 16 :extension? extension? :class "ls-property-type-icon"})
                               [:span.flex.flex-col
                                [:span.ls-property-type-option-name label]
                                [:span.ls-property-type-option-desc
                                 (property-config/property-type-description type)]]]))))))
     (when show-type-change-hints?
       (ui/tooltip (svg/info)
                   [:span (t :property/type-change-warning)]))]))

(hsx/defc node-type-step
  "A new node property's toolbar once its type is chosen: the type, and the
   select that filters its nodes by tag. The tag chooser opens with it."
  [property opts on-done]
  (let [[open? set-open!] (hooks/use-state true)
        ;; Like other popups, the chooser stays inside the area of a dialog
        ;; the row is in.
        [boundary trigger-ref] (use-toolbar-list-boundary)]
    [:<>
     [:span.ls-property-chosen-type
      (interpolate-rich-text-node (t :property/chosen-type)
                                  [(property-type-option-label :node)])]
     (shui/popover
      {:open open?
       :on-open-change set-open!}
      (shui/popover-trigger
       {:as-child true}
       (shui/button
        {:ref trigger-ref
         :variant :secondary
         :size :sm
         :class "ls-property-toolbar-select"}
        [:span (t :property/filter-nodes-by-tag)]
        (ui/icon "selector" {:size 14})))
      (shui/popover-content
       (cond-> {:class "ls-property-tag-filter"
                :align "start"
                :side "bottom"
                :side-offset 4
                :collision-padding 8}
         boundary (assoc :collision-boundary boundary
                         :avoid-collisions false))
       (property-config/class-select property (assoc opts
                                                     :on-hide on-done
                                                     :multiple-choices? false
                                                     :default-open? true
                                                     :no-class? true))))]))

(declare property-key-bullet-icon)

(hsx/defc property-select
  [select-opts]
  (let [[properties set-properties!] (hooks/use-state nil)
        [q set-q!] (hooks/use-state "")]
    (hooks/use-effect!
     (fn []
       (p/let [repo (state/get-current-repo)
               properties (if (:class-schema? select-opts)
                            (property-handler/get-class-property-choices)
                            (db-model/get-all-properties repo {:remove-ui-non-suitable-properties? true
                                                               :block (:block select-opts)}))]
         (set-properties! properties)))
     [])
    (hooks/use-effect!
     (fn []
       (p/let [repo (state/get-current-repo)
               block (when-not (string/blank? q)
                       (db-async/<get-block repo q {:children? false}))
               internal-page-exists? (ldb/internal-page? block)]
         (when internal-page-exists?
           (set-properties!
            (cons (assoc block :convert-page-to-property? true) properties)))))
     [q])
    (let [transform-fn (:transform-fn select-opts)
          items (->>
                 (map (fn [x]
                        (let [convert? (:convert-page-to-property? x)]
                          {:label (if convert?
                                    (t :property/convert-page-to-property (:block/title x))
                                    (let [property-title (or (db-property/built-in-display-title x t)
                                                             (:block/title x))
                                          ident (:db/ident x)
                                          ns' (some-> ident (namespace))
                                          plugin? (some-> ident (api-block/plugin-property-key?))
                                          _plugin-name (and plugin? (second (re-find #"^plugin\.property\.([^.]+)" ns')))]
                                      [:span.ls-property-option.flex.gap-2.items-center
                                       {:title (str ident)}
                                       ;; The bullet its row shows once added: its
                                       ;; icon, its type's, or the plain square.
                                       (if plugin?
                                         [:span.bullet-container (ui/icon "puzzle" {:size 16 :class "opacity-50"})]
                                         (property-key-bullet-icon x nil))
                                       [:strong.font-normal property-title
                                        (when plugin? [:span.ml-1.text-xs.opacity-40 (str "" _plugin-name)])]]))
                           ;; The bullet is in the label (above), not a tile.
                           :icon (when-not convert? false)
                           :value (or (:block/uuid x) (:db/ident x))
                           :db/ident (:db/ident x)
                           :block/title (or (db-property/built-in-display-title x t)
                                            (:block/title x))
                           :convert-page-to-property? convert?})) properties)
                 (util/distinct-by-last-wins (fn [item] (or (:value item) (:db/ident item)))))
          property-transform-fn (fn [results input]
                                  (let [results (prefer-exact-property-title-match results input)
                                        tags-item (when (= "tags" (string/lower-case (or input "")))
                                                    (some #(when (= :block/tags (:db/ident %)) %) items))
                                        results (if tags-item
                                                  (cons tags-item (remove #(= :block/tags (:db/ident %)) results))
                                                  results)]
                                    (cond-> results
                                      (fn? transform-fn)
                                      (transform-fn input))))]
      [:div.ls-property-add.flex.flex-row.items-center.property-key
       {:data-keep-selection true}
       [:div.ls-property-key
        (select/select (merge
                        {:items items
                         :grouped? true
                         :extract-fn :block/title
                         :dropdown? false
                         :close-modal? false
                         :new-case-sensitive? true
                         :show-new-when-not-exact-match? true
                         ;; :exact-match-exclude-items (fn [s] (contains? excluded-properties s))
                         :input-default-placeholder (t :property/add-or-change)
                         :on-input set-q!
                         :choose-first-on-enter? true
                         :transform-fn property-transform-fn}
                        select-opts))]])))

(hsx/defc property-icon
  [property property-type]
  (let [type (or (:logseq.property/type property) property-type :default)
        ident (:db/ident property)
        icon (cond
	               (= ident :block/tags)
	               "hash"
	               (string/starts-with? (str ident) ":plugin.")
	               "puzzle"
	               :else
	               (case type
	                 :number "number"
	                 :date "calendar"
	                 :datetime "calendar"
	                 :checkbox "checkbox"
	                 :url "link"
	                 :property "letter-p"
	                 :page "page"
	                 :node "point-filled"
	                 :asset "letter-a"
	                 nil))]
	    (if icon
	      (ui/icon icon {:class "opacity-50"
	                     :size 15})
	      [:span.bullet-container
	       [:span.bullet]])))

(defn- property-input-on-chosen
  [block *property *property-key *show-new-property-config? {:keys [class-schema? remove-property? view-parent]}]
  (fn [{:keys [value label convert-page-to-property?]}]
    (let [property (cond
                     (uuid? value) (db/entity [:block/uuid value])
                     (keyword? value) (db/entity value))
          _ (reset! *property-key (if property
                                    (if convert-page-to-property? (:block/title property) label)
                                    value))
          batch? (pv/batch-operation?)]
      (if (and property remove-property?)
        (let [block-ids (map :block/uuid (pv/get-operating-blocks block))]
          (property-handler/batch-remove-block-property!
           block-ids
           (:db/ident property)
           {:preserve-task-tag? (= :logseq.class/Task (:db/ident view-parent))})
          (shui/popup-hide!))
        (do
          (when (and *show-new-property-config? (not (ldb/property? property)))
            (reset! *show-new-property-config? true))
          (reset! *property property)
          (when-not convert-page-to-property?
            (let [property' (some-> (:db/id property) db/entity)]
              (when (and property' (ldb/property? property'))
                (let [add-class-property? (and (ldb/class? block) class-schema?)
                      type (:logseq.property/type property')
                      default-or-url? (and (contains? #{:default :url} type)
                                           (not (seq (:property/closed-values property'))))]
                  (cond
                    add-class-property?
                    (p/do!
                     (pv/<add-property! block (:db/ident property') "" {:class-schema? class-schema?})
                     (shui/popup-hide!))

                    (and batch? (or (= :checkbox type) (and batch? default-or-url?)))
                    nil

                    (= :checkbox type)
                    (p/do!
                     (ui/hide-popups-until-preview-popup!)
                     (shui/popup-hide!)
                     (let [value (if-some [value (:logseq.property/scalar-default-value property')]
                                   value
                                   false)]
                       (pv/<add-property! block (:db/ident property') value {:exit-edit? true})))

                    default-or-url?
                    (pv/<create-new-block! block property' "" {:batch-op? true})

                    (or (not= :default type)
                        (and (= :default type) (seq (:property/closed-values property'))))
                    (reset! *show-new-property-config? false)))))))))))

(defn- property-description-title
  [property]
  (let [property' (or (some-> (:db/id property) db/entity) property)]
    (:block/title (:logseq.property/description property'))))

(hsx/defc property-key-title
  [block property class-schema?]
  (let [title (db-property/built-in-display-title property t)
        description (property-description-title property)
        key-title (shui/trigger-as
                   :a
                   {:tabIndex 0
                    :class "property-k flex select-none jtrigger w-full"
                    :on-pointer-down (fn [^js e]
                                       (when (util/meta-key? e)
                                         (route-handler/redirect-to-page! (:block/uuid property))
                                         (.preventDefault e)))
                    :on-click (fn [^js/MouseEvent e]
                                (when-not (util/meta-key? e)
                                  (shui/popup-show! (.-target e)
                                                    (fn []
                                                      (property-config/property-dropdown property block {:debug? (.-altKey e)
                                                                                                         :class-schema? class-schema?}))
                                                    {:content-props
                                                     {:class "ls-property-dropdown as-root"
                                                      :onEscapeKeyDown (fn [e]
                                                                         (util/stop e)
                                                                         (shui/popup-hide!)
                                                                         (when-let [input (state/get-input)]
                                                                           (.focus input)))}
                                                     :align "start"
                                                     :dropdown-menu? true
                                                     :as-dropdown? true})))}

                   title)]
    (if (string/blank? description)
      key-title
      (ui/tooltip
       key-title
       [:div.max-w-96.whitespace-pre-wrap description]))))

(defn- property-type-icon
  "Icon for the property type; fallback when no custom icon is set."
  [property property-type]
  (let [type (or (:logseq.property/type property) property-type :default)
        ident (:db/ident property)
        icon (cond
               (= ident :logseq.property.class/extends) "child-node"
               (= ident :logseq.property.class/properties) "page-property"
               (= ident :block/tags) "hash"
               (string/starts-with? (str ident) ":plugin.") "puzzle"
               :else
               (case type
                 :number "number"
                 :date "calendar"
                 :datetime "calendar"
                 :checkbox "checkbox"
                 :url "link"
                 :property "property"
                 :page "page"
                 :node "node"
                 :default nil
                 nil))
        extension? (#{"child-node" "page-property" "node" "property"} icon)]
    (when icon (ui/icon icon (cond-> {:class "opacity-50" :size 16}
                               extension? (assoc :extension? true
                                                 :class "text-gray-10"))))))

(defn- property-key-bullet-icon
  [property property-type]
  (let [icon (:logseq.property/icon property)
        default-icon (property-type-icon property property-type)]
    [:span.bullet-container
     (if icon
       [:span.property-icon (icon-component/icon icon {:size 16 :color? true})]
       (if (and default-icon (not= (:logseq.property/type property) :default))
         default-icon
         [:span.property-bullet.property-bullet-filled-square]))]))

(defn property-key-bullet
  "Property key bullet: filled square if no icon, else the property icon/emoji/image."
  [property property-type]
  [:a.bullet-link-wrap
   (property-key-bullet-icon property property-type)])

(defn property-value-bullet
  "Property value bullet: bordered square, or regular bullet for text."
  [{:keys [type]}]
  [:a.bullet-link-wrap
   [:span.bullet-container
    (cond
      (= type :default) [:span.bullet]
      :else [:span.property-bullet.property-bullet-bordered-square])]])

(hsx/defc property-key-cp
  [block property {:keys [other-position? class-schema?]}]
  (let [icon (:logseq.property/icon property)]
    [:div.property-key-inner.jtrigger-view
     ;; icon picker
     (when-not other-position?
       (let [content-fn (fn [{:keys [id]}]
                          (icon-component/icon-search
                           {:on-chosen
                            (fn [_e icon]
                              (if icon
                                (db-property-handler/set-block-property! (:db/id property)
                                                                         :logseq.property/icon icon)
                                (db-property-handler/remove-block-property! (:db/id property)
                                                                            :logseq.property/icon))
                              (shui/popup-hide! id))
                            :icon-value icon
                            :del-btn? (boolean icon)}))]

         [:div.property-icon
          (shui/trigger-as
           :button.property-m
           (-> (when-not config/publishing?
                 {:on-click (fn [^js e]
                              (shui/popup-show! (.-target e) content-fn
                                                {:as-dropdown? true :auto-focus? true
                                                 :content-props {:onEscapeKeyDown #(.preventDefault %)}}))})
               (assoc :class "flex items-center"))
           (property-key-bullet property (:logseq.property/type property)))]))

     (if config/publishing?
       [:a.property-k.flex.select-none.jtrigger
        {:on-click #(route-handler/redirect-to-page! (:block/uuid property))}
        (db-property/built-in-display-title property t)]
       (property-key-title block property class-schema?))]))

(hsx/defc bidirectional-values-cp
  [entities]
  (let [blocks-container (state/get-component :block/blocks-container)
        container-id (state/use-container-id)
        config {:id (str "bidirectional-" container-id)
                :container-id container-id
                :editor-box (state/get-component :editor/box)
                :default-collapsed? true
                :bidirectional? true
                :page-title? false
                :ref? true
                :hide-block-tags? true
                :hide-block-icon? true}]
    (if (and blocks-container (seq entities))
      [:div.ls-bidirectional-block-container.w-full
       (blocks-container config entities)]
      [:span.opacity-60 (t :view.filter/empty)])))

(defn- icon-id
  [icon]
  (cond
    (string? icon) icon
    (keyword? icon) (name icon)
    (map? icon) (or (:id icon) (get icon "id"))))

(defn- bidirectional-tab-icon
  [class]
  (let [icon (or (:logseq.property/icon class)
                 (some :logseq.property/icon (sort-by :db/id (:block/tags class))))]
    (when (and icon (not= "hash" (icon-id icon)))
      [:span.inline-flex.items-center.shrink-0
       (icon-component/icon icon {:size 16 :color? true})])))

(hsx/defc bidirectional-properties-section
  [bidirectional-properties]
  (when (seq bidirectional-properties)
    (let [normalized-items (map-indexed
                            (fn [idx {:keys [class title entities]}]
                              (let [value (str (or (:db/id class) (str "idx-" idx)))]
                                {:value value
                                 :class class
                                 :title title
                                 :entities entities}))
                            bidirectional-properties)
          default-value (:value (first normalized-items))]
      [:div.w-full.ls-bidirectional-properties.mt-8
        (shui/tabs
        {:defaultValue default-value
         :class "w-full"}
        (shui/tabs-list
         {:class "ls-section-tabs"}
         (for [{:keys [value class title]} normalized-items]
           (shui/tabs-trigger
            {:key (str "bidirectional-tab-" value)
             :value value}
            [:span.ls-section-tab
             [:span.ls-section-tab-icon (bidirectional-tab-icon class)]
             [:span.ls-section-tab-label title]])))
        (for [{:keys [value entities]} normalized-items]
          (shui/tabs-content
           {:key (str "bidirectional-tab-content-" value)
            :value value}
           (bidirectional-values-cp entities))))])))

(hsx/defc ^:large-vars/cleanup-todo property-input
  [block *property-key {:keys [class-schema?]
                        :as opts}]
  (let [*property (hooks/use-memo #(or (:*property opts) (atom nil)) [(:*property opts)])
        *show-new-property-config? (hooks/use-memo #(atom false) [])
        *show-class-select? (hooks/use-memo #(atom false) [])
        *property-schema (hooks/use-memo #(atom {}) [])
        ;; A tag's new property, kept off the tag until its toolbar closes
        ;; (see `new-property-next-step`): nil, `::creating` while it is
        ;; created, `::closed` should the toolbar close meanwhile, then the
        ;; property (`close-pending-class-property!`)
        *pending-class-property (hooks/use-memo #(atom nil) [])
        latest-args-ref (hooks/use-ref nil)
        [property] (hooks/use-atom *property)
        [property-key] (hooks/use-atom *property-key)
        [show-new-property-config?] (hooks/use-atom *show-new-property-config?)
        [show-class-select?] (hooks/use-atom *show-class-select?)
        [property-schema] (hooks/use-atom *property-schema)
        ;; A new property is set up on a toolbar (below)
        toolbar? (boolean (and property-key
                               (or (nil? property) show-new-property-config? show-class-select?)))
        batch? (pv/batch-operation?)
        hide-property-key? (or (pv/direct-value-picker-type? (:logseq.property/type property))
                               (= (:db/ident property) :logseq.property/icon)
                               (pv/select-type? block property)
                               (and
                                batch?
                                (contains? #{:default :url} (:logseq.property/type property))
                                (not (seq (:property/closed-values property))))
                               (and property (ldb/class? property)))]
    (hooks/set-ref! latest-args-ref [block *property-key opts])
    ;; Before it paints: the Add property row lays the toolbar over itself
    ;; (`use-add-property-morph`), and it shows nowhere else first.
    (hooks/use-layout-effect!
     (fn []
       (when toolbar?
         (some-> (:on-toolbar opts) (apply []))))
     [toolbar?])
    (hooks/use-effect!
     (fn []
       (state/set-editor-action! :property-input)
       (let [on-key-down (fn [e]
                           (when (= 27 (.-keyCode e))
                             (shui/popup-hide!)
                             (shui/popup-hide!)
                             (when-let [^js input (state/get-input)]
                               (.focus input))))]
         (.addEventListener js/window "keydown" on-key-down)
         #(do
            (.removeEventListener js/window "keydown" on-key-down)
            (let [[block *property-key {:keys [original-block edit-original-block]}] (hooks/deref latest-args-ref)
                  editing-default-property? (and original-block (state/get-edit-block)
                                                 (not= (:db/id original-block) (:db/id (state/get-edit-block))))]
              ;; A tag's new property joins the tag once the toolbar
              ;; closes: on choosing its type, or for a node property its
              ;; tag filter (or skipping it), and also on Esc or a click
              ;; outside, unfiltered then; or once it has been created,
              ;; should the toolbar close before.
              (close-pending-class-property! *pending-class-property block)
              (when *property-key (reset! *property-key nil))
              (when (and original-block edit-original-block)
                (edit-original-block {:editing-default-property? editing-default-property?})))
            (state/set-editor-action! nil))))
     [])
    [:div.ls-property-input.flex.flex-1.flex-row.items-center.flex-wrap.gap-1
     (if property-key
       ;; A new property is set up on a toolbar: its name, then its type,
       ;; then for a node the tag its values are filtered by. A value to
       ;; pick comes after that, in place of the toolbar.
       (let [step (cond
                    (or (nil? property) show-new-property-config?) :type
                    show-class-select? :tag
                    :else :value)]
         [:div.ls-property-add.gap-1.flex.flex-1.flex-row.items-center
          {:class (when toolbar? "is-toolbar")
           :data-step (name step)}
          (cond
            toolbar?
            [:div.flex.flex-row.items-center.property-key.gap-1
             (property-key-bullet-icon nil nil)
             [:div property-key]]

            (not hide-property-key?)
            [:div.flex.flex-row.items-center.property-key.gap-1
             (when-not (:db/id property) (property-icon property (:logseq.property/type property-schema)))
             (if (:db/id property)                              ; property exists already
               (property-key-cp block property opts)
               [:div property-key])])
          [:div.ls-property-add-controls.flex.flex-row.items-center.gap-2
           {:on-pointer-down (fn [e] (util/stop-propagation e))}
           (case step
             :type
             (let [adding? (= show-new-property-config? :adding-property)]
               (property-type-select property (merge opts
                                                     {:*property *property
                                                      :*property-name *property-key
                                                      :*property-schema *property-schema
                                                      :*pending-class-property *pending-class-property
                                                      :default-open? true
                                                      :disabled? adding?
                                                      :chosen-type (when adding? (:logseq.property/type property-schema))
                                                      :block block
                                                      :*show-new-property-config? *show-new-property-config?
                                                      :*show-class-select? *show-class-select?})))

             :tag
             (node-type-step property opts
                             ;; A tag's property has no value to pick after its
                             ;; tag: the toolbar closes, and the property joins
                             ;; the tag as it does (on unmount, above), so the
                             ;; row's still copy holds the band until it lands.
                             (if class-schema?
                               #(shui/popup-hide!)
                               #(reset! *show-class-select? false)))

             :value
             (when (and property (not class-schema?))
               (pv/property-value block property (assoc opts :editing? true))))]])

       (let [on-chosen (property-input-on-chosen block *property *property-key *show-new-property-config? opts)
             input-opts {:on-key-down
                         (fn [e]
                           ;; `Backspace` to close property popup and back to editing the current block
                           (when (and (= (util/ekey e) "Backspace")
                                      (= "" (.-value (.-target e))))
                             (util/stop e)
                             (shui/popup-hide!)))}]
         (property-select (merge (:select-opts opts) {:on-chosen on-chosen
                                                      :input-opts input-opts
                                                      :block block
                                                      :class-schema? class-schema?}))))]))

;; "Add property" → combobox morph.
;;
;; The combobox opens as a popover laid over the "Add property" row, placed so
;; that its input text sits on the row label's exact box: the label reads as
;; turning into the input's placeholder while only the "+" and the chrome
;; around it change. The rest of the flow (results, type select, value
;; editors) is the unchanged `property-input` inside that popover.

(def ^:private add-property-morph-class "ls-add-property-morph")

(def ^:private add-property-morph-min-room
  "Height the combobox needs below the row's top edge: its input row plus the
   fixed-height results list of the property dialog. With less, the row's
   scroll container makes up the difference; failing that the list is sized
   to the room left, or the combobox opens the ordinary way when that has
   more. Where that would flip it above the row in a dialog, it opens over
   the row and the dialog body makes room for it instead
   (`add-property-morph-dialog-room`)."
  330)

(defn- scroll-parent
  [^js el]
  (loop [^js node (.-parentElement el)]
    (when node
      (if (and (contains? #{"auto" "scroll" "overlay"}
                          (.-overflowY (js/getComputedStyle node)))
               (> (.-scrollHeight node) (.-clientHeight node)))
        node
        (recur (.-parentElement node))))))

(defn- add-property-morph-room
  "Room around the row's top edge, within the window or, in a dialog, the area
   its popups stay in (above the footer), less shui's collision padding:
   `:below` for the combobox laid over the row, `:above` for one opened the
   ordinary way and flipped above it."
  [^js trigger]
  (let [y (.-top (.getBoundingClientRect trigger))
        [top bottom] (if-let [^js boundary (shui-popup/popup-boundary trigger)]
                       (let [rect (.getBoundingClientRect boundary)]
                         [(max 0 (+ (.-top rect) 8))
                          (min js/window.innerHeight (- (.-bottom rect) 8))])
                       [0 js/window.innerHeight])]
    {:below (- bottom y)
     :above (- y top)}))

(defn- add-property-morph-fits?
  "Whether the combobox should open over the row: with room for its whole
   list, or failing that at least the room it would get flipped above, where
   the ordinary combobox goes. Below, laid over the row, it always has more
   than the ordinary one opened under the row."
  [^js trigger]
  (let [{:keys [below above]} (add-property-morph-room trigger)]
    (or (>= below add-property-morph-min-room)
        (>= below above))))

(defn- make-room-for-add-property-morph!
  "Scrolls the row up just enough for the combobox to drop below it. Instant, so
   the row has settled before it is measured."
  [^js trigger]
  (let [deficit (- add-property-morph-min-room (:below (add-property-morph-room trigger)))]
    (when (pos? deficit)
      (some-> (scroll-parent trigger)
              (.scrollBy #js {:top deficit :behavior "instant"})))))

(defn- add-property-flips-above?
  "Whether the ordinary combobox, opened from `trigger` (the row's button),
   would flip above the row."
  [^js trigger]
  (let [rect (.getBoundingClientRect trigger)]
    (= "top" (shui-popup/auto-side trigger (.-top rect) (.-height rect)))))

(defn- add-property-morph-dialog-room
  "In a dialog, the ordinary combobox flipped above the row would lie over the
   dialog's own content: its title, and the rows above. There the combobox
   opens over the row instead, and the dialog body makes room for it
   (`make-dialog-room-for-add-property-morph!`), as it does for a combobox
   that has room enough over the row. The body (the `[data-popup-boundary]`)
   when that is so."
  [^js trigger]
  (when-let [^js boundary (shui-popup/popup-boundary trigger)]
    (when (add-property-flips-above? trigger)
      boundary)))

(def ^:private add-property-morph-dialog-room-class
  "Marks a combobox making room in a dialog body: its list is sized to the
   room it has to the px (add_property_morph.css), as that is what the body
   scrolls to fit."
  "is-making-dialog-room")

(defn- opening-gesture-tail-fn
  "A predicate for the rest of a double-click that opened the combobox with
   `opening-click`: a press where that click was, moments later. Making room
   can scroll the row up from under the pointer, and that press would then pick
   the result it lands on, or close the combobox from outside it while it is
   still growing."
  [^js opening-click]
  (if (pos? (.-detail opening-click)) ; 0: Enter or Space
    (let [x (.-clientX opening-click)
          y (.-clientY opening-click)
          at (js/performance.now)]
      (fn [^js e]
        (and (some? e)
             (< (- (js/performance.now) at) 500)
             (< (js/Math.abs (- (.-clientX e) x)) 4)
             (< (js/Math.abs (- (.-clientY e) y)) 4))))
    (constantly false)))

(defn- property-value-column-x
  "Viewport x where the values start in the property list `trigger`, the row's
   button, is part of; nil when the list has no row with a value."
  [^js trigger]
  (some-> (.closest trigger ".ls-properties-area")
          (.querySelector ".property-pair .property-value-container")
          (.getBoundingClientRect)
          (.-left)))

(defn- add-property-morph-content-props
  "Popup content props that lay a popover over `trigger`, the row's button,
   whose `label` it takes the place of. `gesture-tail?` tells the rest of the
   gesture that opened it (`opening-gesture-tail-fn`)."
  [^js trigger ^js label gesture-tail?]
  (let [trigger-rect (.getBoundingClientRect trigger)
        label-rect (.getBoundingClientRect label)
        label-style (js/getComputedStyle label)
        px #(str % "px")]
    {:class add-property-morph-class
     :side "bottom"
     ;; Bottom side, pulled back up by the row's height: the popover's
     ;; top-left corner lands on the row's.
     :sideOffset (- (.-height trigger-rect))
     :avoidCollisions false
     ;; Reposition every frame, not only on scroll and resize events: the
     ;; row moves its anchor while a dialog re-centres or a page scrolls,
     ;; and nothing else would tell floating-ui.
     :updatePositionStrategy "always"
     :withoutAnimation true
     ;; Esc closes only the combobox, not a dialog the row lives in.
     :onEscapeKeyDown (fn [^js e] (.stopPropagation e))
     ;; shui hands focus back to the row 16ms after closing. Should the
     ;; combobox still be there then (a dialog busy opening), its focus
     ;; trap takes focus back, and it drops to the page when the combobox
     ;; goes. This runs once it has gone: focus the row if nothing is.
     :onCloseAutoFocus (fn [^js e]
                         (let [^js active js/document.activeElement]
                           (when (and (or (nil? active) (= active js/document.body))
                                      (.-isConnected trigger))
                             (.preventDefault e)
                             (.focus trigger))))
     ;; shui's popup closes unless this returns false.
     :onPointerDownOutside (fn [^js e]
                             (if (gesture-tail? (.. e -detail -originalEvent))
                               (let [^js focused js/document.activeElement]
                                 (.preventDefault e)
                                 ;; The press still moves focus out.
                                 (js/setTimeout #(.focus focused) 0)
                                 false)
                               true))
     :onClickCapture (fn [^js e]
                       (when (gesture-tail? e)
                         (.preventDefault e)
                         (.stopPropagation e)))
     ;; A JS object: shui camel-cases the keys of nested maps, which
     ;; custom properties don't survive.
     :style #js {;; The new property's toolbar puts its controls on the
                 ;; values' column, measured from the inside of the
                 ;; popover's 1px border.
                 "--apm-value-x" (some-> (property-value-column-x trigger)
                                         (- (.-left trigger-rect) 1)
                                         px)
                 "--apm-trigger-width" (px (.-width trigger-rect))
                 "--apm-trigger-height" (px (.-height trigger-rect))
                 ;; First guess at the input text offset, assuming a 1px
                 ;; popover border; `pin-add-property-morph-text!` measures it.
                 "--apm-text-x-guess" (px (- (.-left label-rect) (.-left trigger-rect) 1))
                 "--apm-text-y-guess" (px (- (.-top label-rect) (.-top trigger-rect) 1))
                 "--apm-font-size" (.-fontSize label-style)
                 "--apm-font-weight" (.-fontWeight label-style)
                 "--apm-line-height" (.-lineHeight label-style)}}))

(defn- add-property-morph-popup-opts
  "`{:popup-opts :room-boundary}`: popup options that lay the combobox over
   `trigger`, the row's button, opened by `opening-click`, and in a dialog
   the body that makes room for it once it shows
   (`make-dialog-room-for-add-property-morph!`). Nil when the row has no
   label to hand over or the ordinary combobox would have more room
   (`add-property-morph-fits?`) and still open below the row."
  [^js trigger ^js opening-click {:keys [id on-before-hide on-after-hide]}]
  (when-let [^js label (.querySelector trigger ".ls-new-property-label")]
    ;; A dialog body makes room its own way, once the list shows.
    (when-not (shui-popup/popup-boundary trigger)
      (make-room-for-add-property-morph! trigger))
    (let [fits? (add-property-morph-fits? trigger)
          ;; Over the row in a dialog, the body makes room for it however it
          ;; came to open there: by the least that fits it, none when it
          ;; fits as it is.
          room-boundary (if fits?
                          (shui-popup/popup-boundary trigger)
                          (add-property-morph-dialog-room trigger))]
      (when (or fits? room-boundary)
        {:popup-opts
         {:id id
          :align "start"
          :auto-side? false
          ;; It makes its own room (`make-room-for-add-property-morph!`,
          ;; `make-dialog-room-for-add-property-morph!`), measured to the
          ;; boundary's box, which the room shui adds at a boundary's end
          ;; never changes. shui's own making room would scroll the dialog
          ;; body a second time, so it stays out of it until a date picker
          ;; takes over the popover (`hand-over-add-property-morph-room!`).
          :make-room? false
          :on-before-hide on-before-hide
          :on-after-hide on-after-hide
          :content-props (cond-> (add-property-morph-content-props
                                  trigger label (opening-gesture-tail-fn opening-click))
                           room-boundary
                           (-> (update :class str " " add-property-morph-dialog-room-class)
                               ;; It stays inside the body making room for it,
                               ;; also where the row opens it with little room
                               ;; around it, which shui leaves to the window.
                               (assoc :collision-boundary room-boundary
                                      :collision-padding 8)))}
         :room-boundary room-boundary}))))

(defn- lay-add-property-toolbar-over-row!
  "The ordinary combobox `popup-id`, opened from `trigger` when the morph had
   no room, has turned into a new property's toolbar: lays it over the row,
   as the morph's toolbar is, so the toolbar sits on the row the property
   will take rather than on the row above it or below the row. False when
   the popup has gone."
  [popup-id ^js trigger]
  (let [^js label (.querySelector trigger ".ls-new-property-label")]
    (if-let [[_ config] (and label (shui-popup/get-popup popup-id))]
      (let [rect (.getBoundingClientRect trigger)]
        ;; One update: the toolbar is placed in the frame it appears in.
        (shui-popup/upsert-popup!
         {:id popup-id
          :auto-side? false
          ;; Same position `popup-show!` takes from an element
          :position [(.-left rect) (.-top rect) (.-width rect) (.-height rect)]
          :content-props (merge (:content-props config)
                                (add-property-morph-content-props
                                 trigger label (constantly false)))})
        true)
      false)))

(defn- add-property-morph-content
  []
  (js/document.querySelector
   (str "." add-property-morph-class ":not(.ls-add-property-morph-ghost)")))

(def ^:private add-property-list-min-rows
  "Rows a list in the Add property flow keeps in a dialog, short of room: it
   is sized to the room it has down to these, and the body scrolls past its
   heading for these only (`dialog-room-delta`)."
  5)

(defn- add-property-list
  "The list open in the Add property flow, given its popover `content`: the
   combobox's results, or once it has turned into a new property's toolbar,
   the list opened from that (the type select, the tag chooser).
   `{:content :viewport :rows :whole?}`: that list's popper content, its
   scroll area, its rows, and whether the body makes room to show it whole
   (the combobox's only: the lists after it are sized to the room left, as
   they were)."
  [^js content]
  (if-let [^js results (.querySelector content ".ls-property-key .item-results-wrap")]
    {:content content
     :viewport results
     :rows (.querySelectorAll results ".menu-link")
     :whole? true}
    (when-let [^js list (some (fn [^js trigger]
                                (when (= "true" (.getAttribute trigger "aria-expanded"))
                                  (some->> (.getAttribute trigger "aria-controls")
                                           (.getElementById js/document))))
                              (array-seq (.querySelectorAll content ".ls-property-toolbar-select")))]
      (if-let [^js viewport (.querySelector list "[data-radix-select-viewport]")]
        {:content list
         :viewport viewport
         :rows (.querySelectorAll viewport "[role=option]")}
        (when-let [^js viewport (.querySelector list ".item-results-wrap")]
          {:content list
           :viewport viewport
           :rows (.querySelectorAll viewport ".menu-link")})))))

(defn- layout-px
  "`x` on layout's 1/64px grid: rid of the float noise left by taking back a
   transform the popover was given (its 0.01px reads back as 0.0100021)."
  [x]
  (/ (js/Math.round (* x 64)) 64))

(defn- popper-available-height
  "The room Radix measured the popper content `content` has
   (`--radix-popper-available-height`), on layout's grid. NaN until it has."
  [^js content]
  (layout-px (js/parseFloat (.getPropertyValue (js/getComputedStyle content)
                                               "--radix-popper-available-height"))))

(defn- rows-shortfall
  "How many px the scroll area `viewport` is short of showing the first `n` of
   its `rows` whole, as laid out now; negative with room to spare, 0 with no
   rows. `scale`: what a transform (a list zooming in) scales it by on
   screen."
  [^js viewport ^js rows n scale]
  (if (pos? (.-length rows))
    (let [^js last-row (aget rows (dec (min n (.-length rows))))]
      (- (+ (/ (- (.-bottom (.getBoundingClientRect last-row))
                  (.-top (.getBoundingClientRect viewport)))
               scale)
            (.-scrollTop viewport)
            (- (.-clientTop viewport)))
         (.-clientHeight viewport)))
    0))

(defn- add-property-list-room
  "`{:whole :least :has}` for the list `l` (`add-property-list`), as the room
   Radix measures its popper content has (`--radix-popper-available-height`):
   the room it takes to show whole, the room it takes to show its first
   `add-property-list-min-rows` rows, and the room it has. The content and
   its list are sized to that room less a little (shui.css, property.css,
   value.css, add_property_morph.css), so it is probed: laid out with a room,
   and again with what it came out short by. Nil until Radix has measured its
   room.

   It is probed as at the top of its list, whatever the list has been scrolled
   to, and the list is left where it was: a select scrolled down shows a
   button to scroll back up, which is no part of the room its first rows
   take, and laid out whole a list can't stay scrolled."
  [{:keys [^js content ^js viewport ^js rows]}]
  (let [style (.-style content)
        prop "--radix-popper-available-height"
        has (popper-available-height content)]
    (when (and (not (js/isNaN has)) (pos? (.-offsetHeight content)))
      (let [before (.getPropertyValue style prop)
            scroll-top (.-scrollTop viewport)
            ^js up-button (.querySelector content ".ui__select-up-button")
            up-button-display (some-> up-button .-style (.getPropertyValue "display"))
            _ (some-> up-button .-style (.setProperty "display" "none"))
            lay-out! (fn [px] (.setProperty style prop (str px "px")))
            height-at (fn [px] (lay-out! px) (.-offsetHeight content))
            ;; Zooming in, it is drawn smaller than laid out: by its height
            ;; as laid out, a fraction of a px and all, not `offsetHeight`.
            scale (fn [] (/ (.-height (.getBoundingClientRect content))
                            (js/parseFloat (.-height (js/getComputedStyle content)))))
            natural (height-at 100000)
            whole (loop [room natural
                         tries 3]
                    (let [shortfall (- natural (height-at room))]
                      (if (and (pos? shortfall) (pos? tries))
                        (recur (+ room shortfall) (dec tries))
                        room)))
            least (loop [room whole
                         tries 4]
                    (lay-out! room)
                    (let [shortfall (rows-shortfall viewport rows add-property-list-min-rows (scale))]
                      (if (and (> (js/Math.abs shortfall) 0.5) (pos? tries))
                        (recur (+ room shortfall) (dec tries))
                        (+ room (max 0 shortfall)))))]
        (if (string/blank? before)
          (.removeProperty style prop)
          (.setProperty style prop before))
        (when up-button
          (if (string/blank? up-button-display)
            (.removeProperty (.-style up-button) "display")
            (.setProperty (.-style up-button) "display" up-button-display)))
        (set! (.-scrollTop viewport) scroll-top)
        {:whole whole
         ;; Zooming in, its rows measure a hair either side of where they
         ;; are laid out.
         :least (min (layout-px least) whole)
         :has has}))))

(defonce ^:private *text-measure
  (delay (.getContext (js/document.createElement "canvas") "2d")))

(defn- heading-ink-top
  "Viewport y where the letters of the heading in the dialog body `boundary`
   (the title of the page it shows) start: the top of the title's first line
   of text, and below that the room its font keeps above the tallest of them.
   Nil without a title."
  [^js boundary]
  (when-let [^js title (.querySelector boundary ".ls-page-title .is-page-title-row .block-title-wrap")]
    (let [text (doto (js/document.createRange) (.selectNodeContents title))]
      (when-let [^js line (aget (.getClientRects text) 0)]
        (let [^js ctx @*text-measure]
          (set! (.-font ctx) (.-font (js/getComputedStyle title)))
          (let [^js metrics (.measureText ctx (.-textContent title))]
            (+ (.-top line)
               (- (.-fontBoundingBoxAscent metrics)
                  (.-actualBoundingBoxAscent metrics)))))))))

(defn- dialog-room-delta
  "How far (px) the dialog body `boundary` scrolls down for the list `l` of
   the Add property flow (`add-property-list`) opened from the row `trigger`,
   given its `room` (`add-property-list-room`). Never back up. The least that
   shows it whole, as `scrollIntoView` with `block: \"nearest\"` does, for
   the combobox; but no further than keeps the letters of the dialog's
   heading in view (`heading-ink-top`), where it is sized to the room left,
   down to `add-property-list-min-rows` rows. For those rows alone it goes
   further, past the heading; the lists after the combobox only ever scroll
   for them. Never so far that the row leaves the body at the top: there the
   list is sized to the room left, fewer rows and all."
  [^js boundary ^js trigger {:keys [whole?]} {:keys [whole least has]}]
  (let [top (+ (.-top (.getBoundingClientRect boundary)) (.-clientTop boundary))
        ;; shui's collision padding
        headroom (- (.-top (.getBoundingClientRect trigger)) (+ top 8))
        heading (if-let [ink-top (heading-ink-top boundary)]
                  (js/Math.floor (- ink-top top))
                  js/Infinity)
        ;; Short by a sliver at most, its rows show whole. Otherwise to the
        ;; next whole px past what they take, from a whole px too: measured
        ;; as the list zoomed in, that came out a hair over or under one, the
        ;; body scrolling a px more or less from one time to the next. A hair
        ;; over, as it mostly did, it now always is.
        for-rows (let [shortfall (- least has)]
                   (if (> shortfall 0.5) (inc (js/Math.floor shortfall)) 0))]
    (max 0 (js/Math.ceil (min headroom
                              (if whole?
                                (min (- whole has) (max heading for-rows))
                                for-rows))))))

(defn- make-dialog-room-for-add-property-morph!
  "Each frame while the combobox opened over the row in a dialog shows a list
   (its results, then the type select or the tag chooser opened from the
   toolbar it turns into): has the body scroll (`shui-popup/scroll-making-room!`,
   eased, adding room at its end) as `dialog-room-delta` says, as soon as the
   list shows and again should it or the row change, and never back. Until
   then the list is sized to the room it has (add_property_morph.css), so it
   never hangs past the body. Each step moves the combobox's anchor with the
   row (`follow!`)."
  [*session follow!]
  (let [{:keys [^js room-boundary ^js trigger room-for room-offset]} @*session]
    (when (and room-boundary
               (.-isConnected trigger)
               (not (shui-popup/making-room? room-boundary)))
      (when-let [^js content (add-property-morph-content)]
        (when-let [{:keys [^js viewport] ^js list :content :as l} (add-property-list content)]
          (let [row-top (.-top (.getBoundingClientRect trigger))
                ;; Where Radix put it: its wrapper, which no animation of the
                ;; list moves.
                offset (- (.-top (.getBoundingClientRect (or (.-parentElement list) list))) row-top)
                [seen-list seen-offset seen-row-top still] room-offset
                still (if (and (identical? list seen-list)
                               (< (js/Math.abs (- offset seen-offset)) 0.5)
                               (< (js/Math.abs (- row-top seen-row-top)) 0.5))
                        (inc still)
                        0)]
            (swap! *session assoc :room-offset [list offset row-top still])
            ;; Radix places the list a frame or two after the row or its
            ;; toolbar moves (as the toolbar takes the row, as the body
            ;; scrolls), and until then the room it says the list has is the
            ;; room it had: probed once it has stayed put on its row for two
            ;; frames, and again only once the list, its rows, the room Radix
            ;; gives it or the row change. Not as it is scrolled: a select
            ;; then shows its buttons to scroll, which take room from its
            ;; rows' scroll area, not from the room it has.
            (when (>= still 2)
              (let [for' [list (.-scrollHeight viewport) (popper-available-height list) row-top]]
                (when (not= for' room-for)
                  (when-let [room (add-property-list-room l)]
                    (swap! *session assoc :room-for for')
                    (let [delta (dialog-room-delta room-boundary trigger l room)]
                      (when (pos? delta)
                        (shui-popup/scroll-making-room! room-boundary delta follow!)))))))))))))

(defn- text-baseline
  "Viewport y of the baseline of the text in `el`: where an empty inline-block
   placed after it sits."
  [^js el]
  (let [^js probe (js/document.createElement "span")]
    (set! (.. probe -style -cssText) "display:inline-block;width:0;height:0")
    (.appendChild el probe)
    (let [y (.-bottom (.getBoundingClientRect probe))]
      (.remove probe)
      y)))

(defn- composited-ancestor
  "The nearest ancestor of `el` that is painted on a layer of its own
   (`will-change: transform`, as blocks are)."
  [^js el]
  (loop [^js node (.-parentElement el)]
    (when (and node (not= node js/document.body))
      (if (string/includes? (.-willChange (js/getComputedStyle node)) "transform")
        node
        (recur (.-parentElement node))))))

(defn- style-px
  [^js style k]
  (let [v (js/parseFloat (.getPropertyValue style k))]
    (if (js/isNaN v) 0 v)))

(defn- pin-add-property-morph-text!
  "Once the popover is over `trigger`, measure it against the row label and set
   the input's text box onto where the label is painted. Calls `on-placed` then.

   Layout alone is not enough when the row sits at a fraction of a pixel (it
   does in a centred dialog), because text is painted on whole CSS pixels of
   its layer. The label's layer is its block's (`will-change`), and that layer
   itself lands on a whole pixel, so the label is painted at its rounded
   offset across, and on its rounded baseline below that. The popover's text
   is painted on whole pixels of the popover, whose origin Radix leaves on
   half pixels at 2x. So the popover moves by the sub-pixel amount that puts
   its origin on a whole pixel, and the input's padding puts its baseline on
   the label's. Across, glyphs are not snapped: the padding takes the whole
   pixels of the difference and the popover moves by the rest, plus a hair so
   that a glyph on a half device pixel rounds the way the label's does.

   Measures the popover less the shift it set before, so it can run again when
   the row moves. Returns a function that stops it."
  [^js trigger on-placed]
  (let [^js label (.querySelector trigger ".ls-new-property-label")
        deadline (+ (js/performance.now) 1000)
        *frame (atom nil)
        step (fn step []
               (let [^js content (add-property-morph-content)
                     ^js input (some-> content (.querySelector "input.cp__select-input"))
                     ^js style (some-> content (.-style))
                     shift-x (some-> style (style-px "--apm-shift-x"))
                     shift-y (some-> style (style-px "--apm-shift-y"))
                     content-rect (some-> content (.getBoundingClientRect))
                     trigger-rect (.getBoundingClientRect trigger)
                     ;; Its top-left corner on the row's: placed, and not in
                     ;; Radix's measuring frame or still where the row was.
                     placed? (and input
                                  (< (js/Math.abs (- (.-left content-rect) shift-x (.-left trigger-rect))) 1)
                                  (< (js/Math.abs (- (.-top content-rect) shift-y (.-top trigger-rect))) 1))]
                 (if placed?
                   (let [input-style (js/getComputedStyle input)
                         input-rect (.getBoundingClientRect input)
                         label-rect (.getBoundingClientRect label)
                         baseline (text-baseline label)
                         [layer-x layer-y] (if-let [^js layer (composited-ancestor label)]
                                             (let [r (.getBoundingClientRect layer)]
                                               [(.-left r) (.-top r)])
                                             [0 0])
                         ;; The label as painted
                         label-x (+ (.-left label-rect) (- (js/Math.round layer-x) layer-x))
                         label-baseline (+ (js/Math.round layer-y)
                                           (js/Math.round (- baseline layer-y)))
                         content-top (layout-px (- (.-top content-rect) shift-y))
                         shift-y' (- (js/Math.ceil content-top) content-top)
                         dx (layout-px (- label-x (- (.-left input-rect) shift-x)
                                          (js/parseFloat (.-borderLeftWidth input-style))))
                         text-top (- label-baseline
                                     (js/Math.round (- baseline (.-top label-rect))))
                         input-top (+ (layout-px (- (.-top input-rect) shift-y)) shift-y'
                                      (js/parseFloat (.-borderTopWidth input-style)))
                         set-px! #(.setProperty style %1 (str %2 "px"))]
                     (set-px! "--apm-text-x" (js/Math.floor dx))
                     ;; + a hair: at a tie the label's glyphs round right
                     (set-px! "--apm-shift-x" (+ (- dx (js/Math.floor dx)) 0.01))
                     (set-px! "--apm-text-y" (js/Math.round (- text-top input-top)))
                     (set-px! "--apm-shift-y" shift-y')
                     (on-placed))
                   (when (< (js/performance.now) deadline)
                     (reset! *frame (js/requestAnimationFrame step))))))]
    (reset! *frame (js/requestAnimationFrame step))
    #(some-> @*frame js/cancelAnimationFrame)))

(def ^:private add-property-morph-settle-ms
  "How long a closed combobox waits for its property to land in the list before
   handing the row back anyway."
  600)

(def ^:private add-property-morph-fade-ms
  "The still copy's fade (add_property_morph.css), and a little."
  200)

(def ^:private add-property-morph-ghost-linger-ms
  "The longest the faded still copy stays should its fade never end (no frames
   run, say). Invisible and inert by then, it is harmless meanwhile."
  2000)

(defn- clear-add-property-morph-ghost!
  "Fades the still copy out and removes it once its fade has ended: when the
   opacity transition finishes, however fast animations run (a recorder slows
   them, not timers), or at once when there is none (reduced motion). Calling
   it again on the same copy does nothing; removing it early is harmless."
  [^js ghost]
  (when (and ghost (not (.contains (.-classList ghost) "is-leaving")))
    (.add (.-classList ghost) "is-leaving")
    (let [;; Reading the animations brings the style up to date, so the fade
          ;; the class starts is among them.
          fades (when (and (.-isConnected ghost) (.-getAnimations ghost))
                  (filterv #(= "opacity" (.-transitionProperty ^js %))
                           (.getAnimations ghost)))]
      (if (empty? fades)
        (.remove ghost)
        (let [*timer (atom nil)
              remove! (fn []
                        (js/clearTimeout @*timer)
                        (.remove ghost))]
          (reset! *timer (js/setTimeout remove! add-property-morph-ghost-linger-ms))
          ;; Ended: gone the frame after the one that paints it at 0, rather
          ;; than at its last step short of 0. Cancelled (the copy left the
          ;; page first): gone all the same.
          (.then (js/Promise.all (map #(.-finished ^js %) fades))
                 #(js/requestAnimationFrame remove!)
                 remove!))))))

(def ^:private add-property-morph-ghost-stripped-attrs
  "What the still copy of the combobox must not carry, whatever Radix put there:
   the copy's root and everything in it stay out of the page's ids (the
   combobox is still mounted) and the accessibility tree."
  ["id" "role" "aria-labelledby" "aria-describedby" "aria-controls"
   "aria-activedescendant" "aria-expanded" "aria-selected" "aria-modal"
   "aria-haspopup"])

(defn- strip-add-property-morph-ghost-semantics!
  "Takes the ids, roles and ARIA relationships and states off the still copy,
   its root included (`querySelectorAll` leaves the element it is called on
   out). Its `aria-hidden` and `inert` are set after."
  [^js ghost]
  (doseq [attr add-property-morph-ghost-stripped-attrs
          ^js el (cons ghost (array-seq (.querySelectorAll ghost (str "[" attr "]"))))]
    (.removeAttribute el attr)))

(defn- leave-add-property-morph-ghost!
  "Leaves a still copy of the closing combobox where it was. The combobox closes
   a moment before the property it added lands in the list (that write is
   async); without the copy the row would blink empty in between."
  []
  (when-let [^js content (add-property-morph-content)]
    (let [rect (.getBoundingClientRect content)
          ^js ghost (.cloneNode content true)
          inputs (.querySelectorAll content "input")
          ghost-inputs (.querySelectorAll ghost "input")]
      ;; A clone copies attributes, not what was typed.
      (dotimes [i (.-length inputs)]
        (set! (.-value (aget ghost-inputs i)) (.-value (aget inputs i))))
      (strip-add-property-morph-ghost-semantics! ghost)
      (.add (.-classList ghost) "ls-add-property-morph-ghost")
      (.setAttribute ghost "aria-hidden" "true")
      (set! (.-inert ghost) true)
      (doto (.-style ghost)
        ;; Radix gives its content `pointer-events: auto` of its own.
        (.setProperty "pointer-events" "none")
        ;; Where the combobox was, margin and all: the toolbar's margin
        ;; (add_property_morph.css) would move it.
        (.setProperty "margin" "0")
        (.setProperty "left" (str (.-left rect) "px"))
        (.setProperty "top" (str (.-top rect) "px"))
        (.setProperty "width" (str (.-width rect) "px"))
        (.setProperty "height" (str (.-height rect) "px")))
      (.appendChild js/document.body ghost)
      ;; The copy takes over in the frame it appears in: the combobox goes
      ;; when its popup unmounts, which can come a frame later. Not hidden,
      ;; which would drop its focus before it hands it back.
      (.setProperty (.-style content) "opacity" "0" "important")
      ;; Its row hands it back within the settle time; should the row go first
      ;; (a route change), it goes by itself.
      (js/setTimeout #(clear-add-property-morph-ghost! ghost)
                     (+ add-property-morph-settle-ms add-property-morph-fade-ms))
      ghost)))

(defn- add-property-morph-before-hide!
  "The combobox is closing: by `e` (Esc, a click outside), by a key just
   pressed (Esc or Backspace on an empty input), or by picking a property. Only
   picking leaves a still copy, and only while its row is there to take over."
  [*session ^js root e]
  (let [[k at] (:last-key @*session)]
    (some-> (:cancel-pin @*session) (apply []))
    (swap! *session assoc :open? false)
    (if (or (some? e)
            (and (contains? #{"Escape" "Backspace"} k)
                 (< (- (js/performance.now) at) 100)))
      (swap! *session assoc :dismissed? true)
      (when-not (or (:dismissed? @*session)
                    (:ghost @*session)
                    (not (some-> root .-isConnected)))
        (swap! *session assoc :ghost (leave-add-property-morph-ghost!))))))

(defn- add-property-morph-anchor
  "The element the open combobox is anchored to: the stand-in that shui's popup
   puts at the position it is given."
  []
  (some->> (some-> (add-property-morph-content) (.getAttribute "aria-labelledby"))
           (.getElementById js/document)))

(defn- follow-add-property-morph-row!
  "Keeps the open combobox `popup-id` on its row's button. Called every frame
   (`frame?`), and on scroll and resize, which come before the frame's
   callbacks: floating-ui reads the anchor in one of those, and may read it
   before this one.

   While the button moves, this moves the combobox's anchor element, and the
   combobox follows it within the frame (`:updatePositionStrategy`). Nothing
   else runs then: the popup's own state and the text placing wait until the
   button has stayed put for two frames, and run once."
  [*session popup-id ^js root frame?]
  (let [{:keys [open? ^js trigger anchor ^js anchor-el still on-placed]} @*session]
    (when (and open? (.-isConnected trigger))
      (let [rect (.getBoundingClientRect trigger)
            anchor' [(.-left rect) (.-top rect)]]
        (cond
          (not= anchor anchor')
          (let [^js el (if (some-> anchor-el .-isConnected)
                         anchor-el
                         (add-property-morph-anchor))]
            (some-> (:cancel-pin @*session) (apply []))
            (when el
              (set! (.. el -style -left) (str (.-left rect) "px"))
              (set! (.. el -style -top) (str (.-top rect) "px")))
            (swap! *session assoc
                   :anchor anchor'
                   :anchor-el el
                   :top (.-top (.getBoundingClientRect root))
                   :still 0))

          (not (and frame? still))
          nil

          (< still 2)
          (swap! *session update :still inc)

          :else
          (do
            (swap! *session dissoc :still)
            ;; Same position `popup-show!` takes from an element
            (shui-popup/update-popup! popup-id :position
                                      [(.-left rect) (.-top rect)
                                       (.-width rect) (.-height rect)])
            (swap! *session assoc :cancel-pin
                   (pin-add-property-morph-text! trigger on-placed))))))))

(defn- hand-over-add-property-morph-room!
  "Once the combobox `popup-id` has moved on to a date or datetime property's
   picker, hands making room over to shui (`:make-room?`), as the picker opened
   from a value has it: the dialog body or the page scrolls so the picker shows
   whole, and again as it grows (its Repeat settings), instead of the popover
   scrolling inside. The morph made room for the combobox only, before it
   opened; shui measures from where the row is now, laid over by the popover
   (its negative side offset), on the side it opened on. So only one of them
   scrolls at a time, and neither counts the other's room."
  [*session popup-id]
  (when (and (not (:room-handed-over? @*session))
             (some-> (add-property-morph-content)
                     (.querySelector ".ls-property-date-picker")))
    (swap! *session assoc :room-handed-over? true)
    (shui-popup/update-popup! popup-id :make-room? true)))

(defn- watch-add-property-morph!
  "While the combobox is open: notes the keys pressed, for
   `add-property-morph-before-hide!`, and calls `(follow! frame?)` on scroll
   and resize, and every frame: the layout can also settle a frame after them,
   with no event to say so. Returns the cleanup."
  [*session follow!]
  (let [on-key-down (fn [^js e]
                      (swap! *session assoc :last-key [(.-key e) (js/performance.now)]))
        on-move (fn [_] (follow! false))
        *frame (atom nil)
        step (fn step []
               (follow! true)
               (reset! *frame (js/requestAnimationFrame step)))]
    (.addEventListener js/window "keydown" on-key-down true)
    (.addEventListener js/window "resize" on-move)
    (.addEventListener js/document "scroll" on-move #js {:capture true :passive true})
    (reset! *frame (js/requestAnimationFrame step))
    #(do (.removeEventListener js/window "keydown" on-key-down true)
         (.removeEventListener js/window "resize" on-move)
         (.removeEventListener js/document "scroll" on-move #js {:capture true :passive true})
         (some-> @*frame js/cancelAnimationFrame))))

(defn- await-add-property-morph-row!
  "Calls `hand-back!` once the row `root` has moved from `top`, or after the
   settle time. Returns the cleanup."
  [^js root top hand-back!]
  (let [deadline (+ (js/performance.now) add-property-morph-settle-ms)
        *frame (atom nil)
        step (fn step []
               (if (or (not= top (.-top (.getBoundingClientRect root)))
                       (> (js/performance.now) deadline))
                 (hand-back!)
                 (reset! *frame (js/requestAnimationFrame step))))]
    (step)
    #(some-> @*frame js/cancelAnimationFrame)))

(defn- use-add-property-morph
  "The row's side of the morph. Returns `[morph open! open?]`.

   `morph` is nil while the row shows, :open from the click until the combobox
   is over the row (the row still shows: the combobox can take a few frames to
   place), :covered while it is, and :settling from the combobox closing until
   the row has moved below the property it added, so the row never flashes in
   its old place.

   `(open! trigger click)` returns `{:popup-opts :morph? :on-toolbar}`: popup
   options that open the combobox over `trigger` (`:morph?`), or else the
   ordinary way, below or above the row. A new property's toolbar is laid
   over the row either way: the ordinary combobox moves there when it turns
   into one (`:on-toolbar`, called by `property-input`), and from then on it
   is the morph's, the row its band. `(open?)` is true from the combobox
   being over the row until it closes.

   While open, the combobox moves with the row (a scroll, a resized window
   re-centring a dialog): it stands in for the row, and what was typed stays.
   If the row goes (a route change), the combobox closes with it."
  [*root]
  (let [[morph set-morph!] (hooks/use-state nil)
        popup-id (hooks/use-memo #(keyword "ls-add-property-morph" (str (random-uuid))) [])
        ;; {:open?      the combobox is showing
        ;;  :trigger    the row's button
        ;;  :anchor     [left top] of the button where the combobox was put
        ;;  :anchor-el  the combobox's anchor element, once the row has moved
        ;;  :still      frames the row has stayed put since it moved
        ;;  :on-placed  called when the text is placed over the label
        ;;  :cancel-pin stops `pin-add-property-morph-text!`
        ;;  :top        the row's top, to tell when it has moved after closing
        ;;  :last-key   [key time] of the last key pressed while open
        ;;  :dismissed? closed by Esc, Backspace or a click outside
        ;;  :ghost      see `leave-add-property-morph-ghost!`
        ;;  :room-boundary see `make-dialog-room-for-add-property-morph!`
        ;;  :room-for   [list, its scroll height, its room, row top] it made room for last
        ;;  :room-offset [list, its top less the row's, the row's top, frames it has stayed so]
        ;;  :room-handed-over? see `hand-over-add-property-morph-room!`}
        *session (hooks/use-memo #(atom nil) [])
        hand-back! (fn []
                     (clear-add-property-morph-ghost! (:ghost @*session))
                     (some-> ^js (:room-boundary @*session)
                             (.removeAttribute "data-add-property-open"))
                     (swap! *session dissoc :ghost)
                     (set-morph! nil))
        on-before-hide (fn [e]
                         (add-property-morph-before-hide! *session (hooks/deref *root) e)
                         nil)
        on-after-hide (fn []
                        ;; An ordinary combobox that never was over the row
                        ;; (it closed before any toolbar) has nothing to hold.
                        (if (or (:dismissed? @*session) (nil? (:trigger @*session)))
                          (hand-back!)
                          (set-morph! :settling)))
        on-placed #(set-morph! (fn [m] (if (= m :open) :covered m)))
        start-session! (fn [^js trigger]
                         (let [rect (.getBoundingClientRect trigger)]
                           (swap! *session assoc
                                  :open? true
                                  :trigger trigger
                                  :anchor [(.-left rect) (.-top rect)]
                                  :top (.-top (.getBoundingClientRect (hooks/deref *root)))
                                  :on-placed on-placed)))
        hooks-opts {:id popup-id
                    :on-before-hide on-before-hide
                    :on-after-hide on-after-hide}
        open! (fn [^js trigger ^js opening-click]
                (clear-add-property-morph-ghost! (:ghost @*session))
                ;; Opened again before the last property landed.
                (some-> ^js (:room-boundary @*session)
                        (.removeAttribute "data-add-property-open"))
                (if-let [{:keys [popup-opts room-boundary]}
                         (add-property-morph-popup-opts trigger opening-click hooks-opts)]
                  (do
                    (reset! *session {:room-boundary room-boundary})
                    ;; No scroll anchoring in the body until the property has
                    ;; landed (add_property_morph.css).
                    (some-> ^js room-boundary (.setAttribute "data-add-property-open" ""))
                    (start-session! trigger)
                    (swap! *session assoc :cancel-pin (pin-add-property-morph-text! trigger on-placed))
                    (set-morph! :open)
                    {:popup-opts popup-opts
                     :morph? true})
                  (do
                    (reset! *session {:ordinary trigger})
                    (set-morph! nil)
                    {:popup-opts hooks-opts
                     ;; The toolbar takes the row: placed over it in the
                     ;; frame it appears in, and the row turns into its band.
                     :on-toolbar (fn []
                                   (when (and (identical? trigger (:ordinary @*session))
                                              (not (:open? @*session))
                                              (lay-add-property-toolbar-over-row! popup-id trigger))
                                     (start-session! trigger)
                                     ;; In a dialog the lists opened from it
                                     ;; keep their rows as the morph's do.
                                     (when-let [^js boundary (shui-popup/popup-boundary trigger)]
                                       (swap! *session assoc :room-boundary boundary)
                                       (.setAttribute boundary "data-add-property-open" ""))
                                     (set-morph! :covered)))})))]
    (hooks/use-effect!
     (fn []
       (case morph
         (:open :covered)
         (let [follow! (fn [frame?]
                         (follow-add-property-morph-row! *session popup-id (hooks/deref *root) frame?))]
           (watch-add-property-morph!
            *session
            (fn [frame?]
              (follow! frame?)
              (when frame?
                (make-dialog-room-for-add-property-morph! *session #(follow! false))
                (hand-over-add-property-morph-room! *session popup-id)))))

         :settling
         (await-add-property-morph-row! (hooks/deref *root) (:top @*session) hand-back!)

         nil))
     [morph])
    ;; A layout effect: what it removes is gone before the next page paints.
    (hooks/use-layout-effect!
     (fn []
       (fn []
         ;; Gone while open: close the combobox too, as dismissed (no still
         ;; copy). A no-op once it has closed.
         (when (:open? @*session)
           (swap! *session assoc :dismissed? true)
           (shui/popup-hide! popup-id))
         ;; A route change closes popups before it unmounts the row, which
         ;; reads as picking a property. No fade: the page under it is gone.
         (some-> ^js (:ghost @*session) .remove)
         (some-> ^js (:room-boundary @*session)
                 (.removeAttribute "data-add-property-open"))))
     [])
    [morph open! #(boolean (:open? @*session))]))

(hsx/defc new-property
  [block opts]
  (when-not config/publishing?
    (let [icon-only? (:icon-only? opts)
          bottom-property-add-button? (= :block-below (:property-position opts))
          tab-index (:tab-index opts)
          bottom-row-nav? (:bottom-row-nav? opts)
          *root (hooks/use-ref nil)
          [morph open-morph! morph-open?] (use-add-property-morph *root)
          add-new-property!
          (fn [^js e]
            (let [^js trigger (.-currentTarget e)]
              ;; Already open: the second click of a double-click lands here
              ;; before the combobox covers the row.
              (when-not (or (morph-open?)
                            (.hasAttribute trigger "data-popup-active"))
                (let [{:keys [popup-opts morph? on-toolbar]}
                      (when-not (or icon-only? (util/mobile?))
                        (open-morph! trigger e))]
                  (state/pub-event! [:editor/new-property
                                     (cond-> (merge opts {:block block
                                                          :target trigger})
                                       popup-opts
                                       (assoc :popup-opts popup-opts)

                                       on-toolbar
                                       (assoc :on-toolbar on-toolbar)

                                       morph?
                                       ;; The label becomes the placeholder,
                                       ;; so they are the same string.
                                       (assoc :select-opts (assoc (:select-opts opts)
                                                                  :input-default-placeholder (t :property/add-new))))])))))
          button
          (shui/button
             {:variant :secondary
              :size :sm
             :class (str "jtrigger flex"
                         (when-not icon-only? " ls-new-property-row")
                         (when bottom-property-add-button? " bottom-property-add-btn"))
             :tab-index (or tab-index 0)
             :data-bottom-row-nav (when bottom-row-nav? true)
             :aria-label (t :property/add-new)
             :aria-expanded (contains? #{:open :covered} morph)
             ;; Enter and Space reach this as the button's own click: handling
             ;; their key events too opened Space's combobox twice.
             :on-click add-new-property!}
            (ui/icon "plus" {:size 16 :class "bottom-property-action-icon"})
            (when-not icon-only?
              [:span.ls-new-property-label (t :property/add-new)]))]
      [:div.ls-new-property
       {:ref *root
        :class (when (:page-row? opts) "is-page-row")
        :data-morph (some-> morph name)}
       (if icon-only?
         (ui/tooltip button [:span (t :property/add-new)])
         button)])))

(defn- resolve-linked-block-if-exists
  "Properties will be updated for the linked page instead of the refed block.
  For example, the block below has a reference to the page \"How to solve it\",
  we'd like the properties of the class \"book\" (e.g. Authors, Published year)
  to be assigned for the page `How to solve it` instead of the referenced block.

  Block:
  - [[How to solve it]] #book
  "
  [block]
  (if-let [linked-block (:block/link block)]
    (db/sub-block (:db/id linked-block))
    (db/sub-block (:db/id block))))

(defn- show-property-panel-edit-button?
  [property opts]
  (and (contains? #{:date :datetime} (:logseq.property/type property))
       (= :block-below (:property-position opts))))

(defn- empty-panel-property-value?
  [value]
  (or (nil? value)
      (and (map? value)
           (= :logseq.property/empty-placeholder (:db/ident value)))
      (and (coll? value)
           (or (empty? value)
               (every? (fn [item]
                         (and (map? item)
                              (= :logseq.property/empty-placeholder (:db/ident item))))
                       value)))))

(defn- show-property-panel-bullet?
  [property value]
  (let [type (get property :logseq.property/type :default)]
    (or (seq (:property/closed-values property))
        (not (contains? #{:default :url} type))
        (empty-panel-property-value? value))))

(hsx/defc property-row-resizer
  "Per-row draggable resize handle for the property key-column width.
  Drag state lives in plain atoms (React-invisible); on-resize! is called via a ref to
  dodge React batching. All handles in the area sync during drag via querySelectorAll so
  the divider reads as one continuous line. Keyboard (Arrow) + double-click work without
  interact.js; only mouse-drag depends on it."
  [on-resize!]
  (let [*el (hooks/use-ref nil)
        *on-resize-ref (hooks/use-ref on-resize!)
        add-resizing-class #(dom/add-class! js/document.documentElement "is-resizing-buf")
        remove-resizing-class #(dom/remove-class! js/document.documentElement "is-resizing-buf")]

    ;; Keep on-resize! ref in sync with the latest prop
    (set! (.-current *on-resize-ref) on-resize!)

    ;; Setup interact.js draggable — ONE TIME
    (hooks/use-effect!
     (fn []
       (when-let [el (and (fn? js/window.interact) (.-current *el))]
         (let [*start-width (atom nil)
               *dx (atom 0)
               *effective-max (atom 500)
               min-width 124
               max-width 500
               sync-handles! (fn [dx-val]
                               (let [transform (if (zero? dx-val)
                                                 ""
                                                 (str "translate3D(" dx-val "px, 0, 0)"))]
                                 (doseq [handle (array-seq (.querySelectorAll js/document ".property-row-resizer"))]
                                   (dom/set-style! handle :transform transform))))
               interact-instance
               (-> (js/interact el)
                   (.draggable
                    (bean/->js
                     {:listeners
                      {:start (fn []
                                (let [property-key-el (.closest el ".property-key-panel")
                                      ;; Read base width from the CSS var (not offsetWidth,
                                      ;; which reflects calc() indent adjustments).
                                      properties-area (.closest el ".ls-properties-area")
                                      css-var (when properties-area
                                                (.getPropertyValue (.-style properties-area)
                                                                   "--ls-property-key-width"))
                                      current-w (or (when (and css-var (not (string/blank? css-var)))
                                                      (let [v (js/parseInt css-var 10)]
                                                        (when (js/isFinite v) v)))
                                                    (when property-key-el
                                                      (.-offsetWidth property-key-el))
                                                    160)
                                      container-w (if properties-area (.-offsetWidth properties-area) 1000)
                                      in-block? (some? (.closest el ".ls-block .ls-properties-area"))
                                      pct-cap (if in-block? 0.4 0.5)
                                      ;; clamp eff-max >= min-width so a narrow container never
                                      ;; persists a sub-124 width (EC1).
                                      eff-max (max min-width (min max-width (js/Math.floor (* container-w pct-cap))))]
                                  (reset! *start-width current-w)
                                  (reset! *effective-max eff-max)
                                  (reset! *dx 0)
                                  (dom/add-class! el "is-active")))
                       :move (fn [^js e]
                               (let [raw-dx (.-dx e)
                                     prev-dx @*dx
                                     to-dx (+ prev-dx raw-dx)
                                     start-w @*start-width
                                     max-dx (- @*effective-max start-w)
                                     min-dx (- min-width start-w)
                                     clamped (cond
                                               (< to-dx min-dx) min-dx
                                               (> to-dx max-dx) max-dx
                                               :else to-dx)
                                     at-limit? (not= clamped to-dx)]
                                 (if at-limit?
                                   (dom/add-class! el "at-limit")
                                   (dom/remove-class! el "at-limit"))
                                 (reset! *dx clamped)
                                 (sync-handles! clamped)))
                       :end (fn []
                              (let [dx-val @*dx
                                    start-w @*start-width]
                                (when (number? start-w)
                                  (let [w (js/Math.round (+ dx-val start-w))
                                        eff-max @*effective-max
                                        final-w (cond
                                                  (< w min-width) min-width
                                                  (> w eff-max) eff-max
                                                  :else w)]
                                    ;; Optimistic: set the var on ALL property areas (global setting)
                                    (let [width-str (str final-w "px")]
                                      (doseq [area (array-seq (.querySelectorAll js/document ".ls-properties-area"))]
                                        (.setProperty (.-style area) "--ls-property-key-width" width-str)))
                                    ;; Persist: localStorage (instant, survives reload) + DB KV (via callback)
                                    (js/localStorage.setItem "ls-property-key-width" (str final-w))
                                    ((.-current *on-resize-ref) final-w)))
                                ;; Always cleanup
                                (sync-handles! 0)
                                (reset! *start-width nil)
                                (reset! *dx 0)
                                (dom/remove-class! el "is-active")
                                (dom/remove-class! el "at-limit")))}}))
                   (.styleCursor false)
                   (.on "dragstart" add-resizing-class)
                   (.on "dragend" remove-resizing-class)
                   (.on "mousedown" util/stop-propagation))]
           ;; Cleanup on unmount — also clear the global drag-feedback class in case a drag
           ;; was interrupted by the unmount (else it sticks on <html>) (EC5).
           (fn []
             (.unset interact-instance)
             (remove-resizing-class)))))
     [])

    ;; Render
    [:span.property-row-resizer
     {:ref *el
      :role "separator"
      :aria-orientation "vertical"
      :aria-label (t :property/resize-key-column)
      :tab-index 0
      :data-no-dnd true
      ;; @dnd-kit's MouseSensor activates on onMouseDown (TouchSensor on onTouchStart); stop
      ;; THOSE so a resize never starts a reorder. Do NOT stop pointerdown: interact.js delegates
      ;; its drag on document via pointer events, and killing pointerdown here kills the resize
      ;; entirely. mousedown/pointerdown are separate native events, so this is safe.
      :on-mouse-down (fn [e] (.stopPropagation e))
      :on-touch-start (fn [e] (.stopPropagation e))
      :on-click (fn [e] (.stopPropagation e))
      :on-double-click (fn [e]
                         (.stopPropagation e)
                         (js/localStorage.removeItem "ls-property-key-width")
                         ((.-current *on-resize-ref) nil))
      :on-key-down (fn [^js e]
                     (let [step 10
                           code (.-code e)
                           delta (case code
                                   "ArrowLeft" (- step)
                                   "ArrowRight" step
                                   nil)]
                       (when delta
                         (.preventDefault e)
                         (let [current-el (.-currentTarget e)
                               property-key-el (.closest current-el ".property-key-panel")
                               properties-area (.closest current-el ".ls-properties-area")
                               css-var (when properties-area
                                         (.getPropertyValue (.-style properties-area)
                                                            "--ls-property-key-width"))
                               current-w (or (when (and css-var (not (string/blank? css-var)))
                                               (let [v (js/parseInt css-var 10)]
                                                 (when (js/isFinite v) v)))
                                             (when property-key-el
                                               (.-offsetWidth property-key-el))
                                             160)
                               container-w (if properties-area (.-offsetWidth properties-area) 1000)
                               in-block? (some? (.closest current-el ".ls-block .ls-properties-area"))
                               pct-cap (if in-block? 0.4 0.5)
                               eff-max (max 124 (min 500 (js/Math.floor (* container-w pct-cap))))
                               new-w (+ current-w delta)]
                           (when (and (>= new-w 124) (<= new-w eff-max))
                             (js/localStorage.setItem "ls-property-key-width" (str new-w))
                             ((.-current *on-resize-ref) new-w))))))}]))

(hsx/defc property-cp
  [block k v {:keys [sortable-opts resize-handle inherited?] :as opts}]
  (let [property-id (when (keyword? k) (:db/id (db/entity k)))
        property (db/sub-block property-id)
        sortable-opts (when-not inherited? sortable-opts)]
    (when (and (keyword? k) property)
      (let [type (get property :logseq.property/type :default)
            ;; In the Tag properties tab the value column does not show this
            ;; property's value on this block — it shows the property's own
            ;; DESCRIPTION (see the `:class-schema?` branch further down). So
            ;; the panel's bullet and its empty styling have to be decided from
            ;; the description too. Deciding them from the block's value instead
            ;; meant the bullet was always drawn, and once a description existed
            ;; it arrived with a bullet of its own — two bullets side by side.
            schema-row? (:class-schema? opts)
            [panel-property panel-value] (if schema-row?
                                           [(db/entity :logseq.property/description)
                                            (:logseq.property/description property)]
                                           ;; When the block carries no value of
                                           ;; its own, the value column falls back
                                           ;; to the property's default and renders
                                           ;; it as a block — bullet included. The
                                           ;; bullet decision has to follow that
                                           ;; fallback, or a defaulted row is judged
                                           ;; empty, draws a placeholder bullet, and
                                           ;; ends up with two.
                                           [property (if (empty-panel-property-value? v)
                                                       (:logseq.property/default-value property)
                                                       v)])
            empty-value? (empty-panel-property-value? panel-value)
            show-panel-bullet? (show-property-panel-bullet? panel-property panel-value)
            property-key-cp' (property-key-cp block property (select-keys opts [:class-schema?]))]
        [:div {:key (str "property-pair-" (:db/id block) "-" (:db/id property))
               :class (util/classnames ["property-pair property-panel-row"
                                        {:property-panel-row-empty empty-value?}])
               :data-property-title (:block/title property)
               :data-property-type (name type)}
         (if (seq sortable-opts)
           (dnd/sortable-item
            (assoc sortable-opts :class "property-key-panel")
            [:<> property-key-cp'
             (when resize-handle (property-row-resizer (:on-resize! resize-handle)))])
           [:div.property-key-panel
            property-key-cp'
            (when resize-handle (property-row-resizer (:on-resize! resize-handle)))])

         (let [block' (assoc block (:db/ident property) v)]
           [:div.ls-block.property-value-container.property-value-panel
            (when show-panel-bullet?
              [:div.property-panel-bullet {:aria-hidden true}
               ;; Same subject as the bullet decision above, so the placeholder's
               ;; bullet is the shape the description's own bullet will be.
               (property-value-bullet
                {:type (get panel-property :logseq.property/type :default)})])
            [:div.property-value.property-value-panel-inner.flex.flex-1
             (if (:class-schema? opts)
               (pv/property-value property (db/entity :logseq.property/description) opts)
               (pv/property-value block' property (assoc opts :suppress-inline-edit-icon? true)))]
            (when (show-property-panel-edit-button? property opts)
              [:button.property-panel-edit-btn.select-none
               {:type "button"
                :on-click (fn [e]
                            (util/stop e)
                            (when-let [trigger
                                       (some-> (.-currentTarget e)
                                               (.closest ".property-value-panel")
                                               (.querySelector ".jtrigger"))]
                              (.click trigger)
                              (some-> trigger .focus)))}
               (ui/icon "edit" {:size 15})])])]))))

(defn- entity-ref-value?
  [value]
  (and (map? value)
       (or (contains? value :db/id)
           (contains? value :block/uuid))))

(defn- contains-recycled-entity-value?
  [value]
  (cond
    (entity-ref-value? value)
    (ldb/recycled? value)

    (and (coll? value) (not (map? value)))
    (some (fn [item]
            (and (entity-ref-value? item)
                 (ldb/recycled? item)))
          value)

    :else
    false))

(def ^:private class-page-metadata-properties
  ;; enable-bidirectional? + default-icon moved into the title-actions tag settings menu
  [:logseq.property.class/extends])

(defn- properties-for-display
  [block]
  (cond-> (:block/properties block)
    (and (ldb/class? block)
         (not (ldb/built-in? block)))
    (merge (zipmap class-page-metadata-properties
                   (map #(get block %) class-page-metadata-properties))
           (when (nil? (:logseq.property.class/enable-bidirectional? block))
             {:logseq.property.class/enable-bidirectional? false}))))

(defn- filter-recycled-entity-values
  [value]
  (let [active-entity-value? (fn [item]
                               (or (not (entity-ref-value? item))
                                   (not (ldb/recycled? item))))]
    (cond
      (and (entity-ref-value? value) (ldb/recycled? value))
      nil

      (set? value)
      (let [value' (set (filter active-entity-value? value))]
        (when (seq value') value'))

      (vector? value)
      (let [value' (vec (filter active-entity-value? value))]
        (when (seq value') value'))

      (and (coll? value) (not (map? value)))
      (let [value' (vec (filter active-entity-value? value))]
        (when (seq value') value'))

      :else
      value)))

(defn- sanitize-property-values-for-display
  [properties]
  (reduce-kv
   (fn [{:keys [properties recycled-only-property-ids] :as result} property-id property-value]
     (let [property-value' (filter-recycled-entity-values property-value)]
       (if (and (nil? property-value')
                (contains-recycled-entity-value? property-value))
         (assoc result
                :properties (assoc properties property-id nil)
                :recycled-only-property-ids (conj recycled-only-property-ids property-id))
         (assoc result :properties (assoc properties property-id property-value')))))
   {:properties {}
    :recycled-only-property-ids #{}}
   properties))

(hsx/defc ordered-properties
  [block properties* sorted-property-entities opts]
  (let [[properties set-properties!] (hooks/use-state properties*)
        [properties-order set-properties-order!] (hooks/use-state (mapv first properties))
        m (zipmap (map first properties*) (map second properties*))
        properties (mapv (fn [k] [k (get m k)]) properties-order)
        choices (map (fn [[k v]]
                       (let [id (subs (str k) 1)
                             opts (assoc opts :sortable-opts {:id id})]
                         {:id id
                          :value k
                          :content (property-cp block k v opts)})) properties)]
    (hooks/use-effect!
     (fn []
       (when (not= properties properties*)
         (set-properties! properties*))

       (when (not= (set (map first properties*))
                   (set (map first properties)))
         (set-properties-order! (mapv first properties*))))
     [properties*])
    (dnd/items choices
               {:sort-by-inner-element? true
                :on-drag-end (fn [properties-order {:keys [active-id over-id direction]}]
                               (set-properties-order! properties-order)
                               (p/let [;; Before reordering properties,
                                       ;; check if the :block/order of these properties is reasonable.
                                       normalize-tx-data (db-property/normalize-sorted-entities-block-order
                                                          sorted-property-entities)
                                       _ (when (seq normalize-tx-data)
                                           (db/transact! (state/get-current-repo) normalize-tx-data))
                                       move-down? (= direction :down)
                                       over (db/entity (keyword over-id))
                                       active (db/entity (keyword active-id))
                                       over-order (:block/order over)
                                       new-order (if move-down?
                                                   (let [next-order (db-order/get-next-order (db/get-db) nil (:db/id over))]
                                                     (db-order/gen-key over-order next-order))
                                                   (let [prev-order (db-order/get-prev-order (db/get-db) nil (:db/id over))]
                                                     (db-order/gen-key prev-order over-order)))]
                                 (db/transact! (state/get-current-repo)
                                   [{:block/uuid (:block/uuid active)
                                     :block/order new-order}
                                    (outliner-core/block-with-updated-at
                                     {:db/id (:db/id block)})]
                                   {:outliner-op :save-block})))})))

(hsx/defc properties-section
  [block properties opts]
  (when (seq properties)
    (let [sorted-prop-entities (db-property/sort-properties (map (comp db/entity first) properties))
          prop-kv-map (reduce (fn [m [p v]] (assoc m p v)) {} properties)
          properties' (keep (fn [ent] (find prop-kv-map (:db/ident ent))) sorted-prop-entities)]
      (ordered-properties block properties' sorted-prop-entities opts))))

(defonce ^:private *show-hidden-properties-block-ids
  (atom #{}))

(defn toggle-hidden-properties-visibility!
  [block-uuid]
  (when block-uuid
    (swap! *show-hidden-properties-block-ids
           (fn [ids]
             (if (contains? ids block-uuid)
               (disj ids block-uuid)
               (conj ids block-uuid))))))

(defn hidden-properties-visible?
  [block-uuid]
  (contains? @*show-hidden-properties-block-ids block-uuid))

(defn- use-hidden-properties-visible
  [block-uuid]
  (let [[visible? set-visible!] (hooks/use-state (hidden-properties-visible? block-uuid))
        watch-key (hooks/use-memo #(str "hidden-properties-visible-" (random-uuid)) [])]
    (hooks/use-effect!
     (fn []
       (set-visible! (hidden-properties-visible? block-uuid))
       (if block-uuid
         (do
           (add-watch *show-hidden-properties-block-ids watch-key
                      (fn [_key _ref old-ids new-ids]
                        (let [old-visible? (contains? old-ids block-uuid)
                              new-visible? (contains? new-ids block-uuid)]
                          (when (not= old-visible? new-visible?)
                            (set-visible! new-visible?)))))
           (fn []
             (remove-watch *show-hidden-properties-block-ids watch-key)))
         (fn [])))
     [block-uuid])
    visible?))

(defn- hidden-properties-toggle-label
  [show-hidden-properties?]
  (if show-hidden-properties?
    (t :property/collapse-hidden-properties)
    (t :property/show-hidden-properties)))

(defn- display-properties
  [block {:keys [gallery-view? page-title? sidebar-properties? tag-dialog?]} show-empty-and-hidden-properties?]
  (let [current-db (db/get-db)
        page-properties-area? (and (entity-util/page? block)
                                   (or page-title?
                                       sidebar-properties?
                                       tag-dialog?))
        properties* (properties-for-display block)
        {:keys [properties recycled-only-property-ids]}
        (sanitize-property-values-for-display properties*)
        remove-built-in-or-other-position-properties
        (fn [property-pairs show-in-hidden-properties?]
          (remove (fn [property]
                    (let [id (if (vector? property) (first property) property)]
                      (or
                       (= id :block/tags)
                       (when-let [ent (db/entity id)]
                         (or
                          ;; built-in
                          (and (not (ldb/public-built-in-property? ent))
                               (ldb/built-in? ent))
                          ;; other position
                          (when-not (or
                                     page-properties-area?
                                     show-empty-and-hidden-properties?
                                     show-in-hidden-properties?)
                            (outliner-property/property-with-other-position? current-db block ent))
                          (and gallery-view?
                               (contains? #{:logseq.property.class/properties} (:db/ident ent))))))))
                  property-pairs))
        {:keys [all-classes classes-properties]} (outliner-property/get-block-classes-properties current-db (:db/id block))
        classes-properties-set (set (map :db/ident classes-properties))
        block-own-properties (->> properties
                                  (remove (fn [[id _]] (contains? recycled-only-property-ids id)))
                                  (remove (fn [[id _]] (classes-properties-set id)))
                                  ;; tag-level settings live in the title-actions gear, not as rows
                                  (remove (fn [[id _]] (contains? #{:logseq.property.class/default-icon
                                                                    :logseq.property.class/enable-bidirectional?} id))))
        state-hide-empty-properties? (:ui/hide-empty-properties? (state/get-config))
        hide-with-property-id (fn [property-id]
                                (let [property (db/entity property-id)]
                                  (boolean
                                   (cond
                                     show-empty-and-hidden-properties?
                                     false
                                     state-hide-empty-properties?
                                     (nil? (get properties property-id))
                                     (and (:logseq.property/hide-empty-value property)
                                          (nil? (get properties property-id)))
                                     true
                                     :else
                                     (boolean (:logseq.property/hide? property))))))
        property-hide-f (cond
                          config/publishing?
                          ;; Publishing is read only so hide all blank properties as they
                          ;; won't be edited and distract from properties that have values
                          (fn [[property-id property-value]]
                            (or (nil? property-value)
                                (hide-with-property-id property-id)))
                          state-hide-empty-properties?
                          (fn [[property-id property-value]]
                            ;; User's selection takes precedence over config
                            (if (:logseq.property/hide? (db/entity property-id))
                              (hide-with-property-id property-id)
                              (nil? property-value)))
                          :else
                          (comp hide-with-property-id first))
        {block-hidden-properties true
         block-own-properties' false} (group-by property-hide-f block-own-properties)
        class-properties (loop [classes all-classes
                                existing-properties (set (map first block-own-properties'))
                                result []]
                           (if-let [class (first classes)]
                             (let [cur-properties (->> (db-property/get-class-ordered-properties class)
                                                       (map :db/ident)
                                                       (remove existing-properties))]
                               (recur (rest classes)
                                      (set/union existing-properties (set cur-properties))
                                      (if (seq cur-properties)
                                        (into result cur-properties)
                                        result)))
                             result))
        class-property-pairs (->> class-properties
                                  (map (fn [p] [p (get properties p)]))
                                  (remove (fn [[property-id _]]
                                            (contains? recycled-only-property-ids property-id))))
        full-properties (-> (concat block-own-properties'
                                    (remove property-hide-f class-property-pairs))
                            (remove-built-in-or-other-position-properties false))
        hidden-properties (remove (fn [[property-id _]]
                                    (= property-id :logseq.property/query))
                                  (remove-built-in-or-other-position-properties
                                   (concat block-hidden-properties
                                           (filter property-hide-f class-property-pairs))
                                   true))]
    {:full-properties full-properties
     :hidden-properties hidden-properties}))

(defn has-hidden-properties?
  [block opts]
  (let [show-empty-and-hidden-state (some-> @state/state
                                            (get :ui/show-empty-and-hidden-properties?)
                                            deref)
        {:keys [mode show? ids]} show-empty-and-hidden-state
        show-empty-and-hidden-properties? (and show?
                                             (or (= mode :global)
                                                 (and (set? ids) (contains? ids (:block/uuid block)))))
        {:keys [hidden-properties]} (display-properties block opts show-empty-and-hidden-properties?)]
    (boolean (seq hidden-properties))))

(hsx/defc hidden-properties-toggle-button
  [block {:keys [icon-only? tab-index bottom-row-nav? bottom-pill?] :as _opts}]
  (let [block-uuid (:block/uuid block)
        show-hidden-properties? (use-hidden-properties-visible block-uuid)
        label (hidden-properties-toggle-label show-hidden-properties?)]
    (when block-uuid
      (if bottom-pill?
        [:button.bottom-property-pill.bottom-property-pill-focusable.bottom-property-hidden-toggle-btn
         {:type "button"
          :data-bottom-pill-focusable true
          :data-bottom-row-nav (when bottom-row-nav? true)
          :tab-index (or tab-index -1)
          :aria-label label
          :on-click (fn [e]
                      (util/stop e)
                      (toggle-hidden-properties-visibility! block-uuid))}
         (ui/icon (if show-hidden-properties? "chevron-up" "chevron-down")
                  {:size 16 :class "bottom-property-action-icon"})
         label]
        (if icon-only?
          [:div.ls-new-property
           (shui/button
            {:variant :secondary
             :size :sm
             :class "jtrigger flex bottom-property-add-btn"
             :tab-index (or tab-index 0)
             :data-bottom-row-nav (when bottom-row-nav? true)
             :aria-label label
             :on-click (fn [e]
                         (util/stop e)
                         (toggle-hidden-properties-visibility! block-uuid))}
            (ui/icon (if show-hidden-properties? "chevron-up" "chevron-down")
                     {:size 16 :class "bottom-property-action-icon"}))]
          [:div.property-pair.property-panel-row.hidden-properties-toggle-row
           [:div.property-key-panel
            [:button.property-key-inner.jtrigger-view.hidden-properties-toggle-key
             {:type "button"
              :tab-index (or tab-index 0)
              :aria-label label
              :on-click (fn [e]
                          (util/stop e)
                          (toggle-hidden-properties-visibility! block-uuid))}
             [:span.property-icon
              (ui/icon (if show-hidden-properties? "chevron-up" "chevron-down")
                       {:size 16})]
             [:span.property-k label]]]
           [:div.property-value-panel.ls-block.property-value-container]])))))

(hsx/defc hidden-properties-cp
  [block hidden-properties {:keys [show-hidden-properties?] :as opts}]
  (when (and show-hidden-properties? (seq hidden-properties))
    (properties-section block hidden-properties opts)))

(defn- inherited-properties-by-class
  "For a class block, inherited properties grouped by source ancestor (dedup across
   ancestors). Intentionally does NOT subscribe per-ancestor via db/sub-block (a hook,
   illegal in a loop under HSX); trades ancestor-edit live-refresh for correctness."
  [block]
  (let [extends (ldb/get-class-extends block)]
    (loop [remaining extends
           seen #{}
           result []]
      (if-let [ancestor (first remaining)]
        (let [props (->> (db-property/get-class-ordered-properties ancestor)
                         (map :db/ident)
                         (remove seen)
                         (remove #{:logseq.property/icon :logseq.property/query
                                   :logseq.property.class/properties
                                   :logseq.property.class/extends
                                   :logseq.property.class/enable-bidirectional?
                                   :logseq.property.class/default-icon}))]
          (recur (rest remaining)
                 (into seen (set props))
                 (if (seq props)
                   (conj result {:class ancestor :properties (vec props)})
                   result)))
        result))))

(hsx/defc load-bidirectional-properties
  [block root-block-or-page? set-bidirectional-properties!]
  (hooks/use-effect!
   (fn []
     (when (and root-block-or-page? (:db/id block))
       (p/let [result (db-async/<get-bidirectional-properties (:db/id block))]
         (set-bidirectional-properties! result)))
     (fn []))
   [root-block-or-page? (:db/id block)]))

(hsx/defc bidirectional-properties-area
  [target-block opts]
  (let [*bidirectional-properties (hooks/use-memo #(atom nil) [])
        [bidirectional-properties] (hooks/use-atom *bidirectional-properties)
        block (resolve-linked-block-if-exists target-block)
        root-block? (and (= (str (:block/uuid block)) (:id opts))
                         (not (entity-util/page? block)))]
    [:<>
     (load-bidirectional-properties block
                                    (or root-block? (entity-util/page? block))
                                    #(reset! *bidirectional-properties %))
     (bidirectional-properties-section bidirectional-properties)]))

(hsx/defc class-properties-section
  "A tag's own schema: the properties inherited from its ancestors, then the ones
   it declares itself, then the add-property affordance.

   Lifted out of `properties-area` unchanged so that the tab strip above it has a
   single thing to show and hide. The collapsed-ancestor state came with it —
   nothing outside this section ever read it."
  [block {:keys [opts resize-handle hidden-properties show-hidden-properties? id]}]
  (let [*collapsed-parents (hooks/use-memo #(atom #{}) [])
        [collapsed-parents] (hooks/use-atom *collapsed-parents)
        properties (->> (:logseq.property.class/properties block)
                        (map (fn [e] [(:db/ident e)])))
        opts' (assoc opts :class-schema? true :resize-handle resize-handle)
        inherited-groups (inherited-properties-by-class block)
        has-meaningful-extends? (and (seq (:logseq.property.class/extends block))
                                     (not-every? #(contains? #{:logseq.class/Root :logseq.class/Tag} (:db/ident %))
                                                 (:logseq.property.class/extends block)))]
    [:div.tag-properties-content.flex.flex-col.gap-1 {:style {:margin-left 22}}
     ;; Inherited properties, grouped by source ancestor, per-group collapsible
     (when (and has-meaningful-extends? (seq inherited-groups))
       (into [:<>]
             (for [{:keys [class properties]} inherited-groups]
               (let [class-title (:block/title class)
                     class-uuid (:block/uuid class)
                     class-id (:db/id class)
                     collapsed? (contains? collapsed-parents class-id)]
                 ^{:key (str "inherited-" class-id)}
                 [:div.inherited-group
                  [:div.inherited-group-header
                   [:a.inherited-collapse-toggle
                    {:on-click (fn [e]
                                 (util/stop-propagation e)
                                 (swap! *collapsed-parents
                                        (fn [set'] (if (contains? set' class-id)
                                                     (disj set' class-id)
                                                     (conj set' class-id)))))}
                    [:span.control-show.cursor-pointer
                     (ui/rotating-arrow collapsed?)]]
                   [:span.text-xs.text-muted-foreground
                    (t :class/inherited-from) " "
                    [:a.cursor-pointer
                     {:on-click (fn [] (route-handler/redirect-to-page! class-uuid))
                      :style {:color "var(--lx-accent-11, var(--ls-link-text-color))"}}
                     (str "#" class-title)]
                    (when (pos? (count properties))
                      [:<> [:span " \u00b7 "] [:span {:style {:font-size "0.7rem"}} (count properties)]])]]
                  [:div.ls-foldable-content
                   {:class (when collapsed? "is-collapsed")}
                   [:div.ls-foldable-content-inner
                    [:div.inherited-properties-scaffold
                     [:div {:aria-readonly "true"}
                      (properties-section block
                                          (mapv (fn [pk] [pk (get block pk)]) properties)
                                          (assoc opts' :inherited? true))]]]]]))))
     (properties-section block properties opts')
     (hidden-properties-cp block hidden-properties
                           (assoc opts :show-hidden-properties? show-hidden-properties?))
     ^{:key (str id "-class-add-property")}
     [:div.mt-2 [new-property block opts']]]))

(hsx/defc class-settings-section
  "The Tag settings tab: the tag-level settings laid out as property rows.

   Rendered from a fixed list, never from `:block/properties`. A normal property
   row only exists while its property has a value, so deleting the default icon
   retracts the property and takes the whole row with it — a regression this
   codebase has already shipped twice. The rows here are a schema, not a value
   map, so they survive their own delete button.

   Labels and write paths come from `property-config/tag-settings`, the same
   list the title-bar dropdown renders, so the two surfaces cannot drift."
  [block]
  (into [:div.ls-class-settings.flex.flex-col.gap-1]
        (map (fn [{:keys [ident kind label value on-change empty-label page-title]}]
               (let [property (db/entity ident)]
                 ^{:key (str ident)}
                 [:div.property-pair.property-panel-row
                  {:data-property-title label
                   :data-property-type (name (or (:logseq.property/type property) :default))}
                  ;; The real property key, not a lookalike: it brings the bullet,
                  ;; the grid column, the description tooltip and the go-to-property
                  ;; gesture, and it takes its label from the same built-in title
                  ;; the dropdown now uses.
                  [:div.property-key-panel
                   (property-key-cp block property {})]
                  [:div.ls-block.property-value-container.property-value-panel
                   [:div.property-value.property-value-panel-inner.flex.flex-1
                    (case kind
                      :icon
                      (shui/button
                       {:variant :ghost
                        :size :sm
                        :class "!px-1 h-6 text-sm font-normal justify-start"
                        :on-click (fn [^js e]
                                    (shui/popup-show!
                                     (.-target e)
                                     (fn [{:keys [id]}]
                                       (icon-component/icon-search
                                        {:on-chosen (fn [_e icon keep-popup?]
                                                      (on-change icon)
                                                      (when-not (true? keep-popup?)
                                                        (shui/popup-hide! id)))
                                         :icon-value value
                                         :page-title page-title
                                         :del-btn? (some? value)}))
                                     {:align "start" :as-dropdown? true}))}
                       (if value
                         [:span.flex.items-center.gap-2
                          (icon-component/icon value {:size 16 :color? true})]
                         [:span.text-muted-foreground empty-label]))

                      :checkbox
                      (shui/checkbox
                       {:checked value
                        :on-checked-change (fn [checked?] (on-change (boolean checked?)))}))]]])))
        (property-config/tag-settings block)))

(hsx/defc class-config-tabs
  "The strip over a tag's own configuration: its properties, and its settings.

   Both are section labels, not property keys — see the plan's D1. The label of
   each sits on the page spine with its icon in the gutter, matching every other
   left-most label on the page.

   The settings tab is hidden for built-in tags, matching the gate the title-bar
   action already uses (`page.cljs`), so the two doors agree on where settings
   exist at all."
  [block section-opts]
  (let [built-in? (:logseq.property/built-in? block)
        tag-name [[:span.text-gray-11 (str "#" (:block/title block))]]
        properties-count (count (:logseq.property.class/properties block))]
    [:div.ls-class-config.flex.flex-col.mt-2
     (shui/tabs
      {:defaultValue "properties" :class "w-full"}
      (shui/tabs-list
       {:class "ls-section-tabs"}
       (shui/tabs-trigger
        {:value "properties"}
        [:span.ls-section-tab
         [:span.ls-section-tab-icon
          (ui/icon "page-property" {:size 16 :extension? true :class "text-gray-10"})]
         [:span.ls-section-tab-label
          (db-property/built-in-display-title
           (db/entity :logseq.property.class/properties) t)
          [:span.ls-auto-section-sep "\u00b7"]
          [:span.ls-auto-section-count properties-count]]])
       (when-not built-in?
         (shui/tabs-trigger
          {:value "settings"}
          [:span.ls-section-tab
           [:span.ls-section-tab-icon
            (ui/icon "settings" {:size 16 :class "opacity-50"})]
           [:span.ls-section-tab-label (t :class/tag-settings)]])))

      (shui/tabs-content
       {:value "properties"}
       [:<>
        [:div.ls-class-config-desc.text-muted-foreground
         (interpolate-rich-text-node (t :class/tag-properties-desc) tag-name)]
        (class-properties-section block section-opts)])

      (when-not built-in?
        (shui/tabs-content
         {:value "settings"}
         [:<>
          [:div.ls-class-config-desc.text-muted-foreground
           (interpolate-rich-text-node (t :class/tag-settings-desc) tag-name)]
          (class-settings-section block)])))]))

(hsx/defc ^:large-vars/cleanup-todo properties-area
  [target-block {:keys [sidebar-properties? tag-dialog? skip-bidirectional-properties?] :as opts}]
  (let [*bidirectional-properties (hooks/use-memo #(atom nil) [])
        [bidirectional-properties] (hooks/use-atom *bidirectional-properties)
        id (hooks/use-memo #(str (random-uuid)) [])
        block (resolve-linked-block-if-exists target-block)
        show-hidden-properties? (use-hidden-properties-visible (:block/uuid block))
        ;; `tag-dialog?` travels down into every block the dialog renders, so
        ;; taking it at face value put an "Add property" button under each of
        ;; them — including the empty block a freshly created page starts with.
        ;; The dialog configures the PAGE; its blocks are just content.
        show-properties? (or sidebar-properties?
                             (and tag-dialog? (entity-util/page? block)))
        class? (entity-util/class? block)
        show-empty-and-hidden-properties? (let [{:keys [mode show? ids]} (state/use-sub :ui/show-empty-and-hidden-properties?)]
                                            (and show?
                                                 (or (= mode :global)
                                                     (and (set? ids) (contains? ids (:block/uuid block))))))
        {:keys [full-properties hidden-properties]} (display-properties block opts show-empty-and-hidden-properties?)
        current-route-page? (= (str (:block/uuid block)) (state/get-current-page))
        root-block? (and (= (str (:block/uuid block)) (:id opts))
                         (not (entity-util/page? block)))
        show-hidden-properties-toggle-button? (and (seq hidden-properties)
                                                   (or current-route-page?
                                                       root-block?))]
    [:<>
     (when-not skip-bidirectional-properties?
       (load-bidirectional-properties block
                                      root-block?
                                      #(reset! *bidirectional-properties %)))
     (let [has-bidirectional-properties? (seq bidirectional-properties)]
       (cond
         (and (empty? full-properties) (seq hidden-properties) (not root-block?) (not sidebar-properties?)
              (not class?)
              (not show-hidden-properties?)
              (not has-bidirectional-properties?))
         nil

         (and (empty? full-properties) (empty? hidden-properties) (not class?) (not has-bidirectional-properties?))
         (when show-properties?
           ^{:key (str id "-add-property")}
           ;; Alone, without the page properties around it: still a row of
           ;; them, with its "+" in the gutter (property.css).
           [new-property block (cond-> opts
                                 (entity-util/page? block) (assoc :page-row? true))])

         :else
         (let [remove-properties #{:logseq.property/icon :logseq.property/query}
               properties' (->> (remove (fn [[k _v]] (contains? remove-properties k))
                                        full-properties)
                                (remove (fn [[k _v]] (= k :logseq.property.class/properties))))
               show-properties-panel? (seq properties')
               page? (entity-util/page? block)
               page-properties-area? (and page?
                                          (or (:page-title? opts)
                                              sidebar-properties?
                                              tag-dialog?))
               stored-width (let [ls (some-> (js/localStorage.getItem "ls-property-key-width") (js/parseInt 10))]
                              (if (and (number? ls) (js/isFinite ls))
                                ls
                                (ldb/get-key-value (db/get-db) :logseq.kv/property-key-width)))
               resize-handle (when-not config/publishing?
                               {:on-resize! (fn [w]
                                              (if (some? w)
                                                (db/transact! (state/get-current-repo)
                                                  [(ldb/kv :logseq.kv/property-key-width w)])
                                                (db/transact! (state/get-current-repo)
                                                  [[:db/retractEntity :logseq.kv/property-key-width]])))})
               opts' (assoc opts :page-property? page-properties-area? :resize-handle resize-handle)
               plugin-properties (->> (concat full-properties hidden-properties)
                                      (remove (fn [[k _v]] (= k :logseq.property.class/properties)))
                                      (into {}))
               props-for-plugin (when (enable-block-properties-renderers? opts' class?)
                                  (clj->js {:blockId (str (:block/uuid block))
                                            :properties (into {} (map (fn [[k v]]
                                                                        [(subs (str k) 1)
                                                                         (plugin-handler/serialize-property-value-for-plugin v)])
                                                                   plugin-properties))}))
               plugin-renderers (when props-for-plugin
                                  (plugin-handler/get-matched-block-properties-renderers
                                   {:block-id (str (:block/uuid block))
                                    :properties-map plugin-properties
                                    :props props-for-plugin}))
               prepend-renderers (filter #(= "prepend" (:mode %)) plugin-renderers)
               replace-renderer (first (filter #(= "replace" (:mode %)) plugin-renderers))
               append-renderers (remove #(contains? #{"prepend" "replace"} (:mode %)) plugin-renderers)
               show-hidden-properties-area? (and (not class?)
                                                 (or show-hidden-properties-toggle-button?
                                                     (and show-hidden-properties?
                                                          (seq hidden-properties))))
               show-class-properties-area? class?
               show-properties-area? (or (seq prepend-renderers)
                                         replace-renderer
                                         show-properties-panel?
                                         show-hidden-properties-area?
                                         (seq append-renderers)
                                         show-class-properties-area?)]

           [:<>
            (when show-properties-area?
              [:div.ls-properties-area
               {:id id
                :class (util/classnames [{:ls-page-properties page?
                                          :ls-block-properties (not page?)}])
                :style (when stored-width {"--ls-property-key-width" (str stored-width "px")})
                :tab-index 0}
               [:<>
                (mapv (fn [r]
                        (when (fn? (:render r))
                          ^{:key (str "plugin-prepend-" (:key r))}
                          [:> (:render r) props-for-plugin]))
                      prepend-renderers)

                (if (and replace-renderer (fn? (:render replace-renderer)))
                  (when (fn? (:render replace-renderer))
                    ^{:key (str "plugin-replace-" (:key replace-renderer))}
                    [:> (:render replace-renderer) props-for-plugin])
                  (when show-properties-panel?
                    [:div.properties-panel
                     (properties-section block properties' opts')]))

                (when-not class?
                  [:<>
                   (when show-hidden-properties-toggle-button?
                     (hidden-properties-toggle-button block {}))
                   (when (and show-hidden-properties? (seq hidden-properties))
                     [:div.properties-panel
                      (hidden-properties-cp block hidden-properties
                                            (assoc opts' :show-hidden-properties? true))])])

                ;; Wikidata "From Web" suggestion band (renders above Add property when
                ;; this page has stashed suggestions). Decoupled via get-component.
                (when page-properties-area?
                  (when-let [cp (state/get-component :block/wikidata-suggestions)]
                    (cp block)))

                (when (and page? (not class?))
                  ^{:key (str id "-add-property")}
                  [new-property block opts'])

                (mapv (fn [r]
                        (when (fn? (:render r))
                          ^{:key (str "plugin-append-" (:key r))}
                          [:> (:render r) props-for-plugin]))
                      append-renderers)

                (when class?
                  (class-config-tabs block
                                     {:opts opts
                                      :resize-handle resize-handle
                                      :hidden-properties hidden-properties
                                      :show-hidden-properties? show-hidden-properties?
                                      :id id}))]])
            (when-not skip-bidirectional-properties?
              (bidirectional-properties-section bidirectional-properties))])))]))
