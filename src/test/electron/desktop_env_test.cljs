(ns electron.desktop-env-test
  (:require [cljs.test :refer [async deftest is testing]]
            [clojure.string :as string]
            [electron.desktop-env :as desktop-env]
            [promesa.core :as p]))

(deftest desktop-family-and-profile-test
  (testing "classifies common Linux desktop families across XDG_CURRENT_DESKTOP and XDG_SESSION_DESKTOP"
    (is (= :gnome (desktop-env/desktop-family "linux" {:xdg-current-desktop "GNOME"})))
    (is (= :gnome (desktop-env/desktop-family "linux" {:xdg-current-desktop "ubuntu:GNOME"})))
    (is (= :gnome (desktop-env/desktop-family "linux" {:xdg-current-desktop "pop:GNOME"})))
    (is (= :gnome (desktop-env/desktop-family "linux" {:xdg-current-desktop "GNOME-Classic:GNOME"})))
    (is (= :gnome (desktop-env/desktop-family "linux" {:xdg-session-desktop "gnome"})))
    (is (= :kde (desktop-env/desktop-family "linux" {:xdg-current-desktop "KDE"})))
    (is (= :kde (desktop-env/desktop-family "linux" {:xdg-session-desktop "plasma"})))
    (is (= :cosmic (desktop-env/desktop-family "linux" {:xdg-current-desktop "COSMIC"})))
    (is (= :xfce (desktop-env/desktop-family "linux" {:xdg-current-desktop "XFCE"})))
    (is (= :xfce (desktop-env/desktop-family "linux" {:xdg-session-desktop "xfce4"})))
    (is (= :other (desktop-env/desktop-family "linux" {:xdg-current-desktop "Hyprland"})))
    (is (= :other (desktop-env/desktop-family "linux" {})))
    (is (nil? (desktop-env/desktop-family "darwin" {:xdg-current-desktop "GNOME"})))
    (is (nil? (desktop-env/desktop-family "win32" {:xdg-current-desktop "GNOME"}))))

  (testing "resolves registered desktop profiles and returns nil safely for unregistered desktops"
    (is (= "adwaita" (:style-id (desktop-env/desktop-profile :gnome))))
    (is (true? (:auto-enable? (desktop-env/desktop-profile :gnome))))
    (is (nil? (desktop-env/desktop-profile :kde)))
    (is (nil? (desktop-env/desktop-profile :cosmic)))
    (is (nil? (desktop-env/desktop-profile :xfce)))
    (is (nil? (desktop-env/desktop-profile :other)))
    (is (nil? (desktop-env/desktop-profile nil)))))

(deftest gnome-env?-test
  (testing "detects GNOME across common XDG_CURRENT_DESKTOP and XDG_SESSION_DESKTOP formats"
    (is (true? (desktop-env/gnome-env? "linux" {:xdg-current-desktop "GNOME"})))
    (is (true? (desktop-env/gnome-env? "linux" {:xdg-current-desktop "ubuntu:GNOME"})))
    (is (true? (desktop-env/gnome-env? "linux" {:xdg-current-desktop "pop:GNOME"})))
    (is (true? (desktop-env/gnome-env? "linux" {:xdg-current-desktop "GNOME-Classic:GNOME"})))
    (is (true? (desktop-env/gnome-env? "linux" {:xdg-session-desktop "gnome"}))))

  (testing "returns false for non-GNOME desktops and non-Linux platforms"
    (is (false? (desktop-env/gnome-env? "linux" {:xdg-current-desktop "KDE"})))
    (is (false? (desktop-env/gnome-env? "linux" {:xdg-current-desktop "Hyprland"})))
    (is (false? (desktop-env/gnome-env? "linux" {})))
    (is (false? (desktop-env/gnome-env? "darwin" {:xdg-current-desktop "GNOME"})))
    (is (false? (desktop-env/gnome-env? "win32" {:xdg-current-desktop "GNOME"})))))

(deftest session-type-test
  (testing "normalizes XDG_SESSION_TYPE and falls back to Wayland/X11 display vars"
    (is (= "wayland" (desktop-env/session-type "linux" {:xdg-session-type "Wayland"})))
    (is (= "x11" (desktop-env/session-type "linux" {:xdg-session-type "x11"})))
    (is (= "wayland" (desktop-env/session-type "linux" {:wayland-display "wayland-0"})))
    (is (= "x11" (desktop-env/session-type "linux" {:display ":0"})))
    (is (nil? (desktop-env/session-type "linux" {})))
    (is (nil? (desktop-env/session-type "darwin" {:xdg-session-type "wayland"})))))

(deftest parse-button-layout-test
  (testing "parses standard GNOME button-layout formats and strips non-window tokens"
    (is (= {:left [] :right ["minimize" "close"]}
           (desktop-env/parse-button-layout "'appmenu:minimize,close'\n")))
    (is (= {:left [] :right ["close"]}
           (desktop-env/parse-button-layout "':close'")))
    (is (= {:left [] :right ["minimize" "maximize" "close"]}
           (desktop-env/parse-button-layout "'icon:minimize,maximize,close'")))
    (is (= {:left ["close" "minimize" "maximize"] :right []}
           (desktop-env/parse-button-layout "'close,minimize,maximize:'")))
    (is (= {:left ["close"] :right ["minimize" "maximize"]}
           (desktop-env/parse-button-layout "close,spacer:minimize,maximize,menu"))))

  (testing "falls back safely when empty or malformed"
    (is (= desktop-env/default-gnome-button-layout
           (desktop-env/parse-button-layout nil)))
    (is (= desktop-env/default-gnome-button-layout
           (desktop-env/parse-button-layout "''")))
    (is (= desktop-env/default-gnome-button-layout
           (desktop-env/parse-button-layout "'appmenu:'")))))

(deftest parse-gsettings-font-test
  (testing "extracts family name while removing Pango size and trailing style words"
    (is (= "Adwaita Sans" (desktop-env/parse-gsettings-font "'Adwaita Sans 11'\n")))
    (is (= "Adwaita Mono" (desktop-env/parse-gsettings-font "'Adwaita Mono 11'")))
    (is (= "Cantarell" (desktop-env/parse-gsettings-font "'Cantarell Regular 11'")))
    (is (= "Noto Sans CJK SC" (desktop-env/parse-gsettings-font "'Noto Sans CJK SC Medium 10.5'")))
    (is (nil? (desktop-env/parse-gsettings-font nil)))
    (is (nil? (desktop-env/parse-gsettings-font "''")))))

(deftest parse-gsettings-accent-color-test
  (testing "recognizes all 9 official GNOME accent color names"
    (doseq [c ["blue" "teal" "green" "yellow" "orange" "red" "pink" "purple" "slate"]]
      (is (= c (desktop-env/parse-gsettings-accent-color (str "'" c "'\n"))))))
  (testing "rejects unknown or blank values"
    (is (nil? (desktop-env/parse-gsettings-accent-color "'magenta'")))
    (is (nil? (desktop-env/parse-gsettings-accent-color "''")))
    (is (nil? (desktop-env/parse-gsettings-accent-color nil)))))

(deftest parse-portal-appearance-test
  (testing "parses standard XDG Desktop Portal GVariant ReadAll output"
    (let [sample "({'org.freedesktop.appearance': {'contrast': <uint32 1>, 'color-scheme': <uint32 1>, 'reduced-motion': <uint32 1>, 'accent-color': <(0.20784313976764679, 0.51764708757400513, 0.89411765336990356)>}},)"
          parsed (desktop-env/parse-portal-appearance sample)]
      (is (= 1 (:contrast parsed)))
      (is (= 1 (:color-scheme parsed)))
      (is (= 1 (:reduced-motion parsed)))
      (is (= 3 (count (:accent-rgb parsed))))
      (is (< (js/Math.abs (- 0.207843 (first (:accent-rgb parsed)))) 0.001))
      (is (< (js/Math.abs (- 0.517647 (second (:accent-rgb parsed)))) 0.001))
      (is (< (js/Math.abs (- 0.894117 (nth (:accent-rgb parsed) 2))) 0.001))))

  (testing "rejects out-of-range Portal accent-color floats per spec"
    (let [unset-sample "({'org.freedesktop.appearance': {'contrast': <uint32 0>, 'accent-color': <(-1.0, 0.5, 0.5)>}},)"
          over-sample "({'org.freedesktop.appearance': {'accent-color': <(1.5, 0.2, 0.2)>}},)"]
      (is (nil? (:accent-rgb (desktop-env/parse-portal-appearance unset-sample))))
      (is (= 0 (:contrast (desktop-env/parse-portal-appearance unset-sample))))
      (is (nil? (:accent-rgb (desktop-env/parse-portal-appearance over-sample))))))

  (testing "parses Portal button-layout, icon-theme, accent-color name, enable-animations, and fonts from ReadAll output"
    (let [sample "({'org.gnome.desktop.interface': {'icon-theme': <'Adwaita'>, 'accent-color': <'teal'>, 'enable-animations': <false>, 'font-name': <'Adwaita Sans 11'>, 'monospace-font-name': <'Adwaita Mono 11'>}, 'org.freedesktop.appearance': {'contrast': <uint32 0>, 'reduced-motion': <uint32 1>}, 'org.gnome.desktop.wm.preferences': {'button-layout': <'appmenu:minimize,close'>}},)"
          parsed (desktop-env/parse-portal-appearance sample)]
      (is (= "Adwaita" (:icon-theme-raw parsed)))
      (is (= "teal" (:accent-name parsed)))
      (is (false? (:enable-animations parsed)))
      (is (= "appmenu:minimize,close" (:button-layout-raw parsed)))
      (is (= "Adwaita Sans 11" (:ui-font-raw parsed)))
      (is (= "Adwaita Mono 11" (:mono-font-raw parsed)))
      (is (= 0 (:contrast parsed)))
      (is (= 1 (:reduced-motion parsed)))))

  (testing "handles nil, blank, and malformed Portal responses safely"
    (let [empty-expected {:accent-rgb nil
                          :accent-name nil
                          :button-layout-raw nil
                          :icon-theme-raw nil
                          :ui-font-raw nil
                          :mono-font-raw nil
                          :enable-animations nil
                          :contrast nil
                          :reduced-motion nil
                          :color-scheme nil}]
      (is (= empty-expected (desktop-env/parse-portal-appearance nil)))
      (is (= empty-expected (desktop-env/parse-portal-appearance "not-a-gvariant"))))))

(deftest icon-theme-resolution-and-svg-encoding-test
  (testing "sanitizes icon theme names and rejects traversal paths"
    (is (= "Adwaita" (desktop-env/sanitize-icon-theme-name "'Adwaita'\n")))
    (is (= "Papirus-Dark" (desktop-env/sanitize-icon-theme-name "Papirus-Dark")))
    (is (nil? (desktop-env/sanitize-icon-theme-name "../etc")))
    (is (nil? (desktop-env/sanitize-icon-theme-name "a/b")))
    (is (nil? (desktop-env/sanitize-icon-theme-name ""))))

  (testing "parses Inherits from [Icon Theme] section only"
    (let [theme-file "[Icon Theme]\nName=Custom\n# comment\nInherits=Papirus, AdwaitaLegacy, hicolor\n\n[symbolic/ui]\nInherits=Ignored\n"]
      (is (= ["Papirus" "AdwaitaLegacy" "hicolor"]
             (desktop-env/parse-index-theme-inherits theme-file)))))

  (testing "resolves recursive Inherits chain without cycles and appends Adwaita/hicolor fallbacks"
    (let [themes {"Custom" "[Icon Theme]\nInherits=Base,Cycle\n"
                  "Base"   "[Icon Theme]\nInherits=Custom\n"
                  "Cycle"  "[Icon Theme]\nInherits=Custom,Base\n"}]
      (is (= ["Custom" "Base" "Cycle" "Adwaita" "hicolor"]
             (desktop-env/resolve-icon-theme-chain "Custom" #(get themes %))))))

  (testing "validates and encodes symbolic SVG as safe data URI"
    (let [valid-svg "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 16 16\"><path d=\"M4 4l8 8\"/></svg>"
          uri (desktop-env/svg->data-uri valid-svg)]
      (is (string/starts-with? uri "data:image/svg+xml;utf8,"))
      (is (nil? (desktop-env/svg->data-uri "<svg><script>alert(1)</script></svg>")))
      (is (nil? (desktop-env/svg->data-uri "<svg><a href=\"javascript:x\"></a></svg>")))
      (is (nil? (desktop-env/svg->data-uri "not svg")))
      (is (nil? (desktop-env/svg->data-uri (apply str (repeat 40000 "a")))))))

  (testing "finds window control icons across theme Inherits and standard subdirs"
    (let [svg-close "<svg viewBox=\"0 0 16 16\"><path d=\"M4 4l8 8\"/></svg>"
          svg-min   "<svg viewBox=\"0 0 16 16\"><path d=\"M4 10h8\"/></svg>"
          files {"/icons/MyTheme/index.theme" "[Icon Theme]\nInherits=Adwaita\n"
                 "/icons/MyTheme/symbolic/actions/window-close-symbolic.svg" svg-close
                 "/icons/Adwaita/symbolic/ui/window-minimize-symbolic.svg" svg-min}
          found (desktop-env/find-window-control-icons
                 {:icon-theme "MyTheme"
                  :icon-dirs ["/icons"]
                  :path-join-fn (fn [& parts] (string/join "/" parts))
                  :read-file-fn #(get files %)})]
      (is (= (desktop-env/svg->data-uri svg-close) (:close found)))
      (is (= (desktop-env/svg->data-uri svg-min) (:minimize found)))
      (is (nil? (:maximize found)))
      (is (nil? (:restore found))))))

(deftest resolve-accent-palette-test
  (testing "maps all 9 official GNOME accent color names to complete Light/Dark palettes"
    (doseq [c ["blue" "teal" "green" "yellow" "orange" "red" "pink" "purple" "slate"]]
      (let [p (desktop-env/resolve-accent-palette {:accent-name c})]
        (is (= c (:name p)))
        (is (string/starts-with? (:bg p) "#"))
        (is (string? (:bg-hsl p)))
        (is (string? (:primary-fg p)))
        (is (every? #(string? (get-in p [:light %])) [:fg :hover :soft :ring]))
        (is (every? #(string? (get-in p [:dark %])) [:fg :hover :soft :ring])))))

  (testing "matches Portal RGB near official GNOME colors to curated palettes"
    (let [p (desktop-env/resolve-accent-palette
             {:accent-name nil
              :accent-rgb [0.20784313976764679 0.51764708757400513 0.89411765336990356]})]
      (is (= "blue" (:name p)))
      (is (= "#3584e4" (:bg p)))))

  (testing "builds accessible Light/Dark palettes for arbitrary custom Portal RGB values"
    (let [p (desktop-env/resolve-accent-palette
             {:accent-name nil
              :accent-rgb [0.15 0.72 0.52]})]
      (is (= "custom" (:name p)))
      (is (re-matches #"^#[0-9a-f]{6}$" (:bg p)))
      (is (re-matches #"^\d+ \d+% \d+%$" (:bg-hsl p)))
      (is (re-matches #"^#[0-9a-f]{6}$" (get-in p [:light :fg])))
      (is (re-matches #"^#[0-9a-f]{6}$" (get-in p [:light :hover])))
      (is (re-matches #"^#[0-9a-f]{6}$" (get-in p [:dark :fg])))
      (is (re-matches #"^#[0-9a-f]{6}$" (get-in p [:dark :hover])))
      (is (string/starts-with? (get-in p [:light :soft]) "rgba("))
      (is (string/starts-with? (get-in p [:dark :ring]) "rgba("))))

  (testing "returns nil when neither valid name nor valid RGB is available"
    (is (nil? (desktop-env/resolve-accent-palette {:accent-name nil :accent-rgb nil})))
    (is (nil? (desktop-env/resolve-accent-palette {:accent-name "unknown" :accent-rgb [2.0 0.0 0.0]})))))

(deftest portal-setting-changed-line?-test
  (testing "matches relevant Portal SettingChanged chunks and ignores unrelated lines"
    (is (true? (desktop-env/portal-setting-changed-line?
                "/org/freedesktop/portal/desktop: org.freedesktop.portal.Settings.SettingChanged ('org.freedesktop.appearance', 'accent-color', <(0.1, 0.5, 0.8)>)")))
    (is (true? (desktop-env/portal-setting-changed-line?
                "org.freedesktop.portal.Settings.SettingChanged ('org.gnome.desktop.wm.preferences', 'button-layout', <':close'>)")))
    (is (false? (desktop-env/portal-setting-changed-line?
                 "Monitoring signals on object /org/freedesktop/portal/desktop")))
    (is (false? (desktop-env/portal-setting-changed-line? nil)))))

(deftest effective-platform-style-test
  (testing "auto-enables registered auto-enable profiles on Linux and honors explicit overrides"
    (is (= "adwaita" (desktop-env/effective-platform-style {:platform "linux" :desktop-family :gnome :configured nil})))
    (is (nil? (desktop-env/effective-platform-style {:platform "linux" :desktop-family :gnome :configured false})))
    (is (nil? (desktop-env/effective-platform-style {:platform "linux" :desktop-family :kde :configured nil})))
    (is (= "adwaita" (desktop-env/effective-platform-style {:platform "linux" :desktop-family :kde :configured true})))
    (is (nil? (desktop-env/effective-platform-style {:platform "darwin" :desktop-family nil :configured nil})))
    (is (nil? (desktop-env/effective-platform-style {:platform "win32" :desktop-family nil :configured true})))))

(deftest electron-major-version-and-native-csd-test
  (testing "parses Electron major version from semver and prerelease strings"
    (is (= 42 (desktop-env/electron-major-version "42.11.16")))
    (is (= 43 (desktop-env/electron-major-version "43.10.1")))
    (is (= 44 (desktop-env/electron-major-version "44.0.0-beta.2")))
    (is (= 45 (desktop-env/electron-major-version " 45.8.2 ")))
    (is (nil? (desktop-env/electron-major-version nil)))
    (is (nil? (desktop-env/electron-major-version "")))
    (is (nil? (desktop-env/electron-major-version "v43.0.0"))))

  (testing "enables native Linux CSD rounded corners and shadow on Electron 43+"
    (is (false? (desktop-env/native-linux-csd-rounded-shadow? 41)))
    (is (false? (desktop-env/native-linux-csd-rounded-shadow? 42)))
    (is (false? (desktop-env/native-linux-csd-rounded-shadow? nil)))
    (is (true? (desktop-env/native-linux-csd-rounded-shadow? 43)))
    (is (true? (desktop-env/native-linux-csd-rounded-shadow? 44)))
    (is (true? (desktop-env/native-linux-csd-rounded-shadow? 45)))))

(deftest csd-rounding-mode-test
  (testing "returns :native on Electron 43+ when Linux CSD style is active without native titlebar"
    (is (= :native (desktop-env/csd-rounding-mode
                    {:linux? true :platform-style "adwaita" :native-titlebar? false
                     :native-csd-rounded-shadow? true :session-type "wayland" :desktop-family :gnome})))
    (is (= :native (desktop-env/csd-rounding-mode
                    {:linux? true :platform-style "adwaita" :native-titlebar? false
                     :native-csd-rounded-shadow? true :session-type "x11" :desktop-family :xfce}))))

  (testing "returns :css-transparent on Electron < 43 under Wayland or GNOME (Mutter compositor)"
    (is (= :css-transparent (desktop-env/csd-rounding-mode
                             {:linux? true :platform-style "adwaita" :native-titlebar? false
                              :native-csd-rounded-shadow? false :session-type "wayland" :desktop-family :gnome})))
    (is (= :css-transparent (desktop-env/csd-rounding-mode
                             {:linux? true :platform-style "adwaita" :native-titlebar? false
                              :native-csd-rounded-shadow? false :session-type "wayland" :desktop-family :kde})))
    (is (= :css-transparent (desktop-env/csd-rounding-mode
                             {:linux? true :platform-style "adwaita" :native-titlebar? false
                              :native-csd-rounded-shadow? false :session-type "x11" :desktop-family :gnome}))))

  (testing "returns :none on Electron < 43 under non-GNOME X11 (avoids uncomposited black corners)"
    (is (= :none (desktop-env/csd-rounding-mode
                  {:linux? true :platform-style "adwaita" :native-titlebar? false
                   :native-csd-rounded-shadow? false :session-type "x11" :desktop-family :xfce})))
    (is (= :none (desktop-env/csd-rounding-mode
                  {:linux? true :platform-style "adwaita" :native-titlebar? false
                   :native-csd-rounded-shadow? false :session-type "x11" :desktop-family :kde})))
    (is (= :none (desktop-env/csd-rounding-mode
                  {:linux? true :platform-style "adwaita" :native-titlebar? false
                   :native-csd-rounded-shadow? false :session-type "x11" :desktop-family :other})))
    (is (= :none (desktop-env/csd-rounding-mode
                  {:linux? true :platform-style "adwaita" :native-titlebar? false
                   :native-csd-rounded-shadow? false :session-type nil :desktop-family :other}))))

  (testing "returns :none when native titlebar is on, platform style is nil, or non-Linux"
    (is (= :none (desktop-env/csd-rounding-mode
                  {:linux? true :platform-style "adwaita" :native-titlebar? true
                   :native-csd-rounded-shadow? false :session-type "wayland" :desktop-family :gnome})))
    (is (= :none (desktop-env/csd-rounding-mode
                  {:linux? true :platform-style nil :native-titlebar? false
                   :native-csd-rounded-shadow? false :session-type "wayland" :desktop-family :gnome})))
    (is (= :none (desktop-env/csd-rounding-mode
                  {:linux? false :platform-style "adwaita" :native-titlebar? false
                   :native-csd-rounded-shadow? false :session-type "wayland" :desktop-family :gnome})))))

(deftest initial-window-background-color-test
  (testing "returns transparent ARGB for CSD transparent windows and official Logseq surfaces otherwise"
    (is (= "#00000000" (desktop-env/initial-window-background-color {:dark? true :transparent? true})))
    (is (= "#00000000" (desktop-env/initial-window-background-color {:dark? false :transparent? true})))
    (is (= "#002b36" (desktop-env/initial-window-background-color {:dark? true :transparent? false})))
    (is (= "#fff" (desktop-env/initial-window-background-color {:dark? false :transparent? false})))))

(deftest detect-desktop-env-async-test
  (async done
    (let [stub-gsettings (fn [schema key]
                           (p/resolved
                            (case [schema key]
                              ["org.gnome.desktop.wm.preferences" "button-layout"] "'appmenu:minimize,close'"
                              ["org.gnome.desktop.interface" "icon-theme"] "'Adwaita'"
                              ["org.gnome.desktop.interface" "font-name"] "'Adwaita Sans 11'"
                              ["org.gnome.desktop.interface" "monospace-font-name"] "'Adwaita Mono 11'"
                              ["org.gnome.desktop.interface" "accent-color"] "'teal'"
                              nil)))
          stub-icons {:close "data:image/svg+xml;utf8,%3Csvg%3E%3C%2Fsvg%3E"}
          seen-namespaces (atom [])
          stub-portal (fn [namespaces]
                        (swap! seen-namespaces conj namespaces)
                        (p/resolved
                         "({'org.gnome.desktop.interface': {'icon-theme': <'Adwaita'>}, 'org.gnome.desktop.wm.preferences': {'button-layout': <'appmenu:minimize,close'>}, 'org.freedesktop.appearance': {'contrast': <uint32 1>, 'color-scheme': <uint32 0>, 'reduced-motion': <uint32 1>, 'accent-color': <(0.1294, 0.5647, 0.6431)>}},)"))]
      (-> (p/let [gnome-info (desktop-env/<detect-desktop-env!
                              "linux"
                              {:xdg-current-desktop "GNOME"
                               :xdg-session-type "wayland"}
                              (fn [schema key]
                                ;; Simulate Homebrew gsettings returning stale default ':close'
                                (if (= [schema key] ["org.gnome.desktop.wm.preferences" "button-layout"])
                                  (p/resolved "'appmenu:close'")
                                  (stub-gsettings schema key)))
                              stub-portal
                              (fn [theme] (when (= theme "Adwaita") stub-icons))
                              "43.10.1")
                  fallback-info (desktop-env/<detect-desktop-env!
                                 "linux"
                                 {:xdg-current-desktop "GNOME"
                                  :xdg-session-type "x11"}
                                 (fn [_ _] (p/resolved nil))
                                 (fn [_] (p/resolved nil))
                                 (fn [_] {})
                                 "42.11.16")
                  kde-info (desktop-env/<detect-desktop-env!
                            "linux"
                            {:xdg-current-desktop "KDE"
                             :xdg-session-type "x11"}
                            stub-gsettings
                            stub-portal
                            (fn [_] stub-icons)
                            "43.10.1")
                  gnome48-portal-off (desktop-env/<detect-desktop-env!
                                      "linux"
                                      {:xdg-current-desktop "GNOME"
                                       :xdg-session-type "wayland"}
                                      (fn [_ _] (p/resolved nil))
                                      (fn [_]
                                        (p/resolved
                                         "({'org.gnome.desktop.interface': {'enable-animations': <false>}, 'org.freedesktop.appearance': {'contrast': <uint32 0>}},)"))
                                      (fn [_] {})
                                      "42.11.16")
                  gnome48-gsettings-off (desktop-env/<detect-desktop-env!
                                         "linux"
                                         {:xdg-current-desktop "GNOME"
                                          :xdg-session-type "wayland"}
                                         (fn [schema key]
                                           (if (= [schema key] ["org.gnome.desktop.interface" "enable-animations"])
                                             (p/resolved "false\n")
                                             (p/resolved nil)))
                                         (fn [_] (p/resolved nil))
                                         (fn [_] {})
                                         "42.11.16")]
            (is (= [(get-in desktop-env/desktop-profiles [:gnome :portal-namespaces])]
                   @seen-namespaces))
            (is (= {:desktop-family :gnome
                    :gnome? true
                    :style-id "adwaita"
                    :auto-enable? true
                    :session-type "wayland"
                    :native-csd-rounded-shadow? true
                    :button-layout {:left [] :right ["minimize" "close"]}
                    :icon-theme "Adwaita"
                    :window-control-icons stub-icons
                    :ui-font "Adwaita Sans"
                    :mono-font "Adwaita Mono"
                    :accent-color (dissoc (get desktop-env/gnome-accent-palettes "teal") :rgb)
                    :high-contrast? true
                    :reduced-motion? true}
                   gnome-info))
            (is (= {:desktop-family :gnome
                    :gnome? true
                    :style-id "adwaita"
                    :auto-enable? true
                    :session-type "x11"
                    :native-csd-rounded-shadow? false
                    :button-layout {:left [] :right ["close"]}
                    :icon-theme nil
                    :window-control-icons nil
                    :ui-font nil
                    :mono-font nil
                    :accent-color nil
                    :high-contrast? false
                    :reduced-motion? false}
                   fallback-info))
            (is (= {:desktop-family :kde
                    :gnome? false
                    :style-id nil
                    :auto-enable? false
                    :session-type "x11"
                    :native-csd-rounded-shadow? true
                    :button-layout nil
                    :icon-theme nil
                    :window-control-icons nil
                    :ui-font nil
                    :mono-font nil
                    :accent-color nil
                    :high-contrast? false
                    :reduced-motion? false}
                   kde-info))
            (is (true? (:reduced-motion? gnome48-portal-off)))
            (is (true? (:reduced-motion? gnome48-gsettings-off))))
          (p/finally done)))))

(deftest consume-stdout-lines-test
  (testing "buffers partial lines across chunks until newline arrives"
    (let [[lines1 buf1] (desktop-env/consume-stdout-lines
                         ""
                         "org.freedesktop.portal.Settings.Setting")
          [lines2 buf2] (desktop-env/consume-stdout-lines
                         buf1
                         "Changed ('org.freedesktop.appearance', 'accent-color', <1>)\nnext-part")]
      (is (= [] lines1))
      (is (= "org.freedesktop.portal.Settings.Setting" buf1))
      (is (= ["org.freedesktop.portal.Settings.SettingChanged ('org.freedesktop.appearance', 'accent-color', <1>)"]
             lines2))
      (is (true? (desktop-env/portal-setting-changed-line? (first lines2))))
      (is (= "next-part" buf2))))

  (testing "caps partial remainder buffer length when stream has no newlines"
    (let [huge (apply str (repeat 70000 "x"))
          [lines buf] (desktop-env/consume-stdout-lines "" huge)]
      (is (= [] lines))
      (is (= 65536 (count buf))))))

(defn- fake-watcher-proc
  []
  (let [proc-handlers (atom {})
        stdout-handlers (atom {})
        killed? (atom false)
        proc #js {:killed false
                  :stdout #js {:on (fn [event f]
                                     (swap! stdout-handlers assoc event f))}
                  :on (fn [event f]
                        (swap! proc-handlers assoc event f))}]
    (set! (.-kill proc)
          (fn [_sig]
            (reset! killed? true)
            (set! (.-killed proc) true)))
    {:proc proc
     :killed? killed?
     :emit-stdout! (fn [chunk]
                     (when-let [f (get @stdout-handlers "data")]
                       (f chunk)))
     :emit-proc! (fn [event & args]
                   (when-let [f (get @proc-handlers event)]
                     (apply f args)))}))

(deftest appearance-watcher-lifecycle-test
  (testing "buffers split stdout chunks and ignores stale error from replaced process"
    (async done
      (let [changes (atom 0)
            p1 (fake-watcher-proc)
            p2 (fake-watcher-proc)
            env {:xdg-current-desktop "GNOME" :xdg-session-type "wayland"}]
        (desktop-env/start-appearance-watcher! "linux" env #(swap! changes inc) #(:proc p1))
        (desktop-env/start-appearance-watcher! "linux" env #(swap! changes inc) #(:proc p2))
        (is (true? @(:killed? p1)))
        ;; Stale error from p1 must NOT kill p2
        ((:emit-proc! p1) "error" (js/Error. "stale"))
        (is (false? @(:killed? p2)))
        ;; Split SettingChanged signal across two chunks on p2
        ((:emit-stdout! p2) "org.freedesktop.portal.Settings.Setting")
        ((:emit-stdout! p2) "Changed ('org.freedesktop.appearance', 'color-scheme', <uint32 1>)\n")
        (js/setTimeout
         (fn []
           (is (= 1 @changes))
           ;; Trigger another pending debounce, then exit before it fires: timer must be cancelled
           ((:emit-stdout! p2) "SettingChanged ('org.freedesktop.appearance', 'accent-color', <1>)\n")
           ((:emit-proc! p2) "exit" 0 nil)
           (js/setTimeout
            (fn []
              (is (= 1 @changes))
              (desktop-env/stop-appearance-watcher!)
              (done))
            220))
         220)))))
