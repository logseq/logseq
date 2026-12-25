(ns frontend.components.window-controls
  (:require [frontend.components.svg :as svg]
            [frontend.context.i18n :refer [t]]
            [frontend.handler.window :as window-handler]
            [frontend.rfx :as rfx]
            [frontend.ui :as ui]
            [io.factorhouse.hsx.core :as hsx]))

(def ^:private default-classic-layout
  {:left [] :right ["minimize" "maximize" "close"]})

(def ^:private default-gnome-layout
  {:left [] :right ["close"]})

(defn- adwaita-style?
  [platform-style]
  (= "adwaita" platform-style))

(defn resolve-button-layout
  "Returns `{:left [...] :right [...]}` window control buttons for the active
  platform style."
  [{:keys [platform-style desktop-env]}]
  (if-not (some? platform-style)
    default-classic-layout
    (let [{:keys [left right]} (:button-layout desktop-env)]
      (if (or (seq left) (seq right))
        {:left (vec left) :right (vec right)}
        (if (or (= :gnome (:desktop-family desktop-env))
                (:gnome? desktop-env))
          default-gnome-layout
          default-classic-layout)))))

(defn controls-side-width
  "Computes horizontal space (px) reserved for a single side of CSD controls.
  Adwaita matches libadwaita's 34px button hit-box (24px disc + 5px padding),
  3px border-spacing, and 7px outer padding (12px from window edge to disc)."
  [{:keys [platform-style fullscreen? buttons]}]
  (cond
    fullscreen?
    48

    (empty? buttons)
    0

    (adwaita-style? platform-style)
    (+ (* (count buttons) 34)
       (* (dec (count buttons)) 3)
       14)

    :else
    (* (count buttons) 48)))

(defn controls-widths
  "Computes `{:left px :right px}` reserved header widths for CSD window controls."
  [{:keys [window-controls? platform-style fullscreen? button-layout]}]
  (if-not window-controls?
    {:left 0 :right 0}
    (let [{:keys [left right]} button-layout]
      (if fullscreen?
        (if (and (seq left) (empty? right))
          {:left (controls-side-width {:platform-style platform-style :fullscreen? true})
           :right 0}
          {:left 0
           :right (controls-side-width {:platform-style platform-style :fullscreen? true})})
        {:left (controls-side-width {:platform-style platform-style :fullscreen? false :buttons left})
         :right (controls-side-width {:platform-style platform-style :fullscreen? false :buttons right})}))))

(defn- render-adwaita-icon
  [icon-key window-control-icons fallback-svg]
  [:span.window-control-disc
   (if-let [uri (get window-control-icons icon-key)]
     [:span.window-control-icon
      {:aria-hidden true
       :style {:mask-image (str "url(\"" uri "\")")
               :WebkitMaskImage (str "url(\"" uri "\")")}}]
     fallback-svg)])

(defn- render-button
  [kind {:keys [adwaita? maximized? window-control-icons]}]
  (case kind
    "minimize"
    (ui/tooltip
     [:button.button.icon.minimize
      {:on-click window-handler/minimize!}
      (if adwaita?
        (render-adwaita-icon :minimize window-control-icons (svg/adwaita-window-minimize 16))
        (svg/window-minimize))]
     (t :window/minimize))

    "maximize"
    (ui/tooltip
     [:button.button.icon.maximize-toggle
      {:class (if maximized? "restore" "maximize")
       :on-click window-handler/toggle-maximized!}
      (if maximized?
        (if adwaita?
          (render-adwaita-icon :restore window-control-icons (svg/adwaita-window-restore 16))
          (svg/window-restore))
        (if adwaita?
          (render-adwaita-icon :maximize window-control-icons (svg/adwaita-window-maximize 16))
          (svg/window-maximize)))]
     (if maximized? (t :window/restore) (t :window/maximize)))

    "close"
    (ui/tooltip
     [:button.button.icon.close
      {:on-click window-handler/close!}
      (if adwaita?
        (render-adwaita-icon :close window-control-icons (svg/adwaita-window-close 16))
        (svg/window-close))]
     (t :window/close))

    nil))

(defn- render-side
  [side buttons {:keys [adwaita? maximized? fullscreen? window-control-icons]}]
  (when (or fullscreen? (seq buttons))
    [:div.window-controls.flex
     {:class (str (if (= side :left) "is-left" "is-right")
                  (when adwaita? " is-adwaita"))}
     (if fullscreen?
       (ui/tooltip
        [:button.button.icon.fullscreen-toggle
         {:on-click window-handler/toggle-fullscreen!}
         (if adwaita?
           [:span.window-control-disc (ui/icon "arrows-minimize")]
           (ui/icon "arrows-minimize"))]
        (t :window/exit-fullscreen))
       [:<>
        (for [btn buttons]
          ^{:key (str (name side) "-" btn)}
          (render-button btn {:adwaita? adwaita?
                              :maximized? maximized?
                              :window-control-icons window-control-icons}))])]))

(hsx/defc container
  ([] (container {}))
  ([{:keys [platform-style button-layout window-control-icons]}]
   (let [adwaita?    (adwaita-style? platform-style)
         maximized?  (rfx/use-sub [:electron/window-maximized?])
         fullscreen? (rfx/use-sub [:electron/window-fullscreen?])
         {:keys [left right]} (or button-layout default-classic-layout)
         fullscreen-left? (and fullscreen? (seq left) (empty? right))
         fullscreen-right? (and fullscreen? (not fullscreen-left?))]
     [:<>
      (render-side :left
                   (when-not fullscreen? left)
                   {:adwaita? adwaita?
                    :maximized? maximized?
                    :fullscreen? fullscreen-left?
                    :window-control-icons window-control-icons})
      (render-side :right
                   (when-not fullscreen? right)
                   {:adwaita? adwaita?
                    :maximized? maximized?
                    :fullscreen? fullscreen-right?
                    :window-control-icons window-control-icons})])))
