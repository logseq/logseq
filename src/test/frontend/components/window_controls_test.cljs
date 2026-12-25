(ns frontend.components.window-controls-test
  (:require [cljs.test :refer [deftest is testing]]
            [frontend.components.window-controls :as window-controls]
            [frontend.ui :as ui]))

(deftest resolve-button-layout-test
  (testing "non-Adwaita keeps classic right-aligned three-button layout"
    (is (= {:left [] :right ["minimize" "maximize" "close"]}
           (window-controls/resolve-button-layout
            {:adwaita? false
             :desktop-env {:gnome? true
                           :button-layout {:left ["close"] :right []}}}))))

  (testing "Adwaita honors detected GNOME button layout"
    (is (= {:left [] :right ["minimize" "close"]}
           (window-controls/resolve-button-layout
            {:adwaita? true
             :desktop-env {:gnome? true
                           :button-layout {:left [] :right ["minimize" "close"]}}})))
    (is (= {:left ["close" "minimize" "maximize"] :right []}
           (window-controls/resolve-button-layout
            {:adwaita? true
             :desktop-env {:gnome? true
                           :button-layout {:left ["close" "minimize" "maximize"] :right []}}}))))

  (testing "Adwaita falls back gracefully when layout is unavailable"
    (is (= {:left [] :right ["close"]}
           (window-controls/resolve-button-layout
            {:adwaita? true
             :desktop-env {:gnome? true :button-layout nil}})))
    (is (= {:left [] :right ["minimize" "maximize" "close"]}
           (window-controls/resolve-button-layout
            {:adwaita? true
             :desktop-env {:gnome? false :button-layout nil}})))))

(deftest controls-widths-test
  (testing "native titlebar or hidden controls reserve zero width"
    (is (= {:left 0 :right 0}
           (window-controls/controls-widths
            {:window-controls? false
             :adwaita? true
             :fullscreen? false
             :button-layout {:left [] :right ["minimize" "close"]}}))))

  (testing "classic controls reserve 48px per button (144px for 3 buttons)"
    (is (= {:left 0 :right 144}
           (window-controls/controls-widths
            {:window-controls? true
             :adwaita? false
             :fullscreen? false
             :button-layout {:left [] :right ["minimize" "maximize" "close"]}})))
    (is (= {:left 0 :right 48}
           (window-controls/controls-widths
            {:window-controls? true
             :adwaita? false
             :fullscreen? true
             :button-layout {:left [] :right ["minimize" "maximize" "close"]}}))))

  (testing "Adwaita controls compute libadwaita hit-box widths (34px + 3px gap + 14px padding) on left and right"
    (is (= {:left 0 :right 48}
           (window-controls/controls-widths
            {:window-controls? true
             :adwaita? true
             :fullscreen? false
             :button-layout {:left [] :right ["close"]}})))
    (is (= {:left 0 :right 85}
           (window-controls/controls-widths
            {:window-controls? true
             :adwaita? true
             :fullscreen? false
             :button-layout {:left [] :right ["minimize" "close"]}})))
    (is (= {:left 122 :right 0}
           (window-controls/controls-widths
            {:window-controls? true
             :adwaita? true
             :fullscreen? false
             :button-layout {:left ["close" "minimize" "maximize"] :right []}})))
    (is (= {:left 48 :right 0}
           (window-controls/controls-widths
            {:window-controls? true
             :adwaita? true
             :fullscreen? true
             :button-layout {:left ["close" "minimize" "maximize"] :right []}})))))

(deftest system-accent-css-vars-test
  (let [sample-env {:gnome? true
                    :accent-color {:name "teal"
                                   :bg "#2190a4"
                                   :bg-hsl "189 66% 38%"
                                   :primary-fg "0 0% 100%"
                                   :light {:fg "#167485" :hover "#105a68" :soft "rgba(33, 144, 164, 0.14)" :ring "rgba(33, 144, 164, 0.45)"}
                                   :dark {:fg "#7bdff4" :hover "#a3e9f8" :soft "rgba(123, 223, 244, 0.16)" :ring "rgba(123, 223, 244, 0.45)"}}}]
    (testing "applies Light/Dark GNOME accent variables only on default logseq accent"
      (is (= "#167485"
             (get (ui/system-accent-css-vars {:adwaita? true
                                              :desktop-env sample-env
                                              :theme "light"
                                              :accent-color nil})
                  "--adw-system-accent-fg")))
      (is (= "#7bdff4"
             (get (ui/system-accent-css-vars {:adwaita? true
                                              :desktop-env sample-env
                                              :theme "dark"
                                              :accent-color "logseq"})
                  "--adw-system-accent-fg"))))

    (testing "respects explicit user Radix accent color and disabled Adwaita mode"
      (is (nil? (ui/system-accent-css-vars {:adwaita? true
                                            :desktop-env sample-env
                                            :theme "dark"
                                            :accent-color "purple"})))
      (is (nil? (ui/system-accent-css-vars {:adwaita? false
                                            :desktop-env sample-env
                                            :theme "light"
                                            :accent-color nil}))))))
