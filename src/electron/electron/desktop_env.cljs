(ns electron.desktop-env
  "Linux desktop environment (GNOME / Wayland / X11) detection, XDG Desktop
  Portal appearance probing, accent color mapping, and live watcher."
  (:require ["child_process" :as child-process]
            ["fs" :as fs]
            ["os" :as os]
            ["path" :as node-path]
            [clojure.string :as string]
            [promesa.core :as p]))

(def ^:private cmd-timeout-ms 500)
(def ^:private watcher-debounce-ms 120)
(def ^:private max-svg-chars 32768)
(def ^:private max-icon-theme-chain 16)

(def window-control-icon-filenames
  {:minimize "window-minimize-symbolic.svg"
   :maximize "window-maximize-symbolic.svg"
   :restore  "window-restore-symbolic.svg"
   :close    "window-close-symbolic.svg"})

(def ^:private icon-theme-subdirs
  ["symbolic/ui"
   "symbolic/actions"
   "scalable/ui"
   "scalable/actions"
   "16x16/ui"
   "16x16/actions"])

(def ^:private valid-window-buttons
  #{"minimize" "maximize" "close"})

(def ^:private pango-font-style-tokens
  #{"thin" "ultralight" "ultra-light" "extralight" "extra-light"
    "light" "semilight" "semi-light" "book" "regular" "normal"
    "medium" "semibold" "semi-bold" "demibold" "demi-bold"
    "bold" "ultrabold" "ultra-bold" "extrabold" "extra-bold"
    "heavy" "black" "extrablack" "extra-black"
    "italic" "oblique" "roman"
    "ultracondensed" "extracondensed" "condensed" "semicondensed"
    "semiexpanded" "expanded" "extraexpanded" "ultraexpanded"})

(def default-gnome-button-layout
  {:left [] :right ["close"]})

;; Layer 2: Data-driven Linux desktop profile registry.
;; Adding another desktop environment (e.g. :kde with "breeze" or :cosmic) only
;; requires registering a profile entry here and its corresponding CSS sheet.
(def desktop-profiles
  {:gnome {:id :gnome
           :style-id "adwaita"
           :auto-enable? true
           :portal-namespaces ["org.freedesktop.appearance"
                               "org.gnome.desktop.wm.preferences"
                               "org.gnome.desktop.interface"]
           :watch-portal-namespaces #{"org.freedesktop.appearance"
                                      "org.gnome.desktop.interface"
                                      "org.gnome.desktop.wm.preferences"}
           :default-button-layout default-gnome-button-layout}})

(defn desktop-profile
  "Returns the registered profile map for `family`, or nil when none exists."
  [family]
  (get desktop-profiles family))

;; Curated libadwaita 1.6+ (GNOME 47/48) Light & Dark contrast-compliant
;; palettes for the 9 official GNOME accent colors.
(def gnome-accent-palettes
  {"blue"   {:name "blue"
             :rgb [0.2078 0.5176 0.8941]
             :bg "#3584e4"
             :bg-hsl "213 76% 55%"
             :primary-fg "0 0% 100%"
             :light {:fg "#1c71d8" :hover "#1a5fb4" :soft "rgba(53, 132, 228, 0.14)" :ring "rgba(53, 132, 228, 0.45)"}
             :dark  {:fg "#78aeed" :hover "#99c1f1" :soft "rgba(120, 174, 237, 0.16)" :ring "rgba(120, 174, 237, 0.45)"}}
   "teal"   {:name "teal"
             :rgb [0.1294 0.5647 0.6431]
             :bg "#2190a4"
             :bg-hsl "189 66% 38%"
             :primary-fg "0 0% 100%"
             :light {:fg "#167485" :hover "#105a68" :soft "rgba(33, 144, 164, 0.14)" :ring "rgba(33, 144, 164, 0.45)"}
             :dark  {:fg "#7bdff4" :hover "#a3e9f8" :soft "rgba(123, 223, 244, 0.16)" :ring "rgba(123, 223, 244, 0.45)"}}
   "green"  {:name "green"
             :rgb [0.2275 0.5804 0.2902]
             :bg "#3a944a"
             :bg-hsl "131 44% 40%"
             :primary-fg "0 0% 100%"
             :light {:fg "#267534" :hover "#1c5b27" :soft "rgba(58, 148, 74, 0.14)" :ring "rgba(58, 148, 74, 0.45)"}
             :dark  {:fg "#78e989" :hover "#9cf0a8" :soft "rgba(120, 233, 137, 0.16)" :ring "rgba(120, 233, 137, 0.45)"}}
   "yellow" {:name "yellow"
             :rgb [0.7843 0.5333 0.0]
             :bg "#c88800"
             :bg-hsl "41 100% 39%"
             :primary-fg "0 0% 100%"
             :light {:fg "#946300" :hover "#754e00" :soft "rgba(200, 136, 0, 0.15)" :ring "rgba(200, 136, 0, 0.45)"}
             :dark  {:fg "#f5c211" :hover "#f8d352" :soft "rgba(245, 194, 17, 0.16)" :ring "rgba(245, 194, 17, 0.45)"}}
   "orange" {:name "orange"
             :rgb [0.9294 0.3569 0.0]
             :bg "#ed5b00"
             :bg-hsl "23 100% 46%"
             :primary-fg "0 0% 100%"
             :light {:fg "#c44a00" :hover "#9e3b00" :soft "rgba(237, 91, 0, 0.14)" :ring "rgba(237, 91, 0, 0.45)"}
             :dark  {:fg "#ffa348" :hover "#ffbe7b" :soft "rgba(255, 163, 72, 0.16)" :ring "rgba(255, 163, 72, 0.45)"}}
   "red"    {:name "red"
             :rgb [0.902 0.1765 0.2588]
             :bg "#e62d42"
             :bg-hsl "353 79% 54%"
             :primary-fg "0 0% 100%"
             :light {:fg "#c01c28" :hover "#a51d2d" :soft "rgba(230, 45, 66, 0.14)" :ring "rgba(230, 45, 66, 0.45)"}
             :dark  {:fg "#ff7b89" :hover "#ffa3ad" :soft "rgba(255, 123, 137, 0.16)" :ring "rgba(255, 123, 137, 0.45)"}}
   "pink"   {:name "pink"
             :rgb [0.8353 0.3804 0.6]
             :bg "#d56199"
             :bg-hsl "331 58% 61%"
             :primary-fg "0 0% 100%"
             :light {:fg "#b03a74" :hover "#8f2c5d" :soft "rgba(213, 97, 153, 0.14)" :ring "rgba(213, 97, 153, 0.45)"}
             :dark  {:fg "#f69bc6" :hover "#f9b8d7" :soft "rgba(246, 155, 198, 0.16)" :ring "rgba(246, 155, 198, 0.45)"}}
   "purple" {:name "purple"
             :rgb [0.5686 0.2549 0.6745]
             :bg "#9141ac"
             :bg-hsl "285 45% 46%"
             :primary-fg "0 0% 100%"
             :light {:fg "#783291" :hover "#612676" :soft "rgba(145, 65, 172, 0.14)" :ring "rgba(145, 65, 172, 0.45)"}
             :dark  {:fg "#dc8add" :hover "#e6a9e7" :soft "rgba(220, 138, 221, 0.16)" :ring "rgba(220, 138, 221, 0.45)"}}
   "slate"  {:name "slate"
             :rgb [0.4353 0.5137 0.5882]
             :bg "#6f8396"
             :bg-hsl "209 16% 51%"
             :primary-fg "0 0% 100%"
             :light {:fg "#4e6275" :hover "#3d4e5e" :soft "rgba(111, 131, 150, 0.15)" :ring "rgba(111, 131, 150, 0.45)"}
             :dark  {:fg "#a3b7ca" :hover "#bdd0e2" :soft "rgba(163, 183, 202, 0.16)" :ring "rgba(163, 183, 202, 0.45)"}}})

(defn current-env-map
  []
  (let [env (.-env js/process)]
    {:xdg-current-desktop (.-XDG_CURRENT_DESKTOP env)
     :xdg-session-desktop (.-XDG_SESSION_DESKTOP env)
     :xdg-session-type    (.-XDG_SESSION_TYPE env)
     :wayland-display     (.-WAYLAND_DISPLAY env)
     :display             (.-DISPLAY env)}))

(defn- split-desktop-tokens
  [value]
  (if (and (string? value) (not (string/blank? value)))
    (->> (string/split value #":")
         (map #(-> % string/trim string/lower-case))
         (remove string/blank?))
    []))

(defn- gnome-desktop-token?
  [token]
  (or (= token "gnome")
      (string/starts-with? token "gnome-")
      (string/starts-with? token "gnome_")))

(defn- kde-desktop-token?
  [token]
  (or (= token "kde")
      (= token "plasma")
      (string/starts-with? token "kde-")
      (string/starts-with? token "plasma-")))

(defn- cosmic-desktop-token?
  [token]
  (or (= token "cosmic")
      (string/starts-with? token "cosmic-")))

(defn- xfce-desktop-token?
  [token]
  (or (= token "xfce")
      (= token "xfce4")
      (string/starts-with? token "xfce-")))

(defn desktop-family
  "Identifies the Linux desktop environment family (`:gnome`, `:kde`,
  `:cosmic`, `:xfce`, `:other`), or nil on non-Linux platforms."
  ([]
   (desktop-family (.-platform js/process) (current-env-map)))
  ([platform {:keys [xdg-current-desktop xdg-session-desktop]}]
   (when (= platform "linux")
     (let [tokens (concat (split-desktop-tokens xdg-current-desktop)
                          (split-desktop-tokens xdg-session-desktop))]
       (cond
         (some gnome-desktop-token? tokens) :gnome
         (some kde-desktop-token? tokens) :kde
         (some cosmic-desktop-token? tokens) :cosmic
         (some xfce-desktop-token? tokens) :xfce
         :else :other)))))

(defn gnome-env?
  "Returns true when running on Linux under a GNOME desktop session."
  ([]
   (gnome-env? (.-platform js/process) (current-env-map)))
  ([platform env-map]
   (= :gnome (desktop-family platform env-map))))

(defn session-type
  "Returns normalized Linux display session type (\"wayland\", \"x11\", or nil)."
  ([]
   (session-type (.-platform js/process) (current-env-map)))
  ([platform {:keys [xdg-session-type wayland-display display]}]
   (when (= platform "linux")
     (let [explicit (some-> xdg-session-type string/trim string/lower-case not-empty)]
       (cond
         explicit explicit
         (not (string/blank? wayland-display)) "wayland"
         (not (string/blank? display)) "x11"
         :else nil)))))

(defn- strip-gsettings-quotes
  [raw]
  (when (string? raw)
    (let [trimmed (string/trim raw)]
      (if (and (>= (count trimmed) 2)
               (or (and (string/starts-with? trimmed "'")
                        (string/ends-with? trimmed "'"))
                   (and (string/starts-with? trimmed "\"")
                        (string/ends-with? trimmed "\""))))
        (subs trimmed 1 (dec (count trimmed)))
        trimmed))))

(defn- parse-button-side
  [side-str]
  (if (string/blank? side-str)
    []
    (->> (string/split side-str #",")
         (map #(-> % string/trim string/lower-case))
         (filter valid-window-buttons)
         (distinct)
         (vec))))

(defn parse-button-layout
  "Parses GNOME `org.gnome.desktop.wm.preferences button-layout` output into
  `{:left [...] :right [...]}` containing only minimize/maximize/close."
  [raw]
  (let [cleaned (strip-gsettings-quotes raw)]
    (if (string/blank? cleaned)
      default-gnome-button-layout
      (let [colon-idx (string/index-of cleaned ":")
            [left-raw right-raw] (if (some? colon-idx)
                                   [(subs cleaned 0 colon-idx)
                                    (subs cleaned (inc colon-idx))]
                                   ["" cleaned])
            left (parse-button-side left-raw)
            right (parse-button-side right-raw)]
        (if (and (empty? left) (empty? right))
          default-gnome-button-layout
          {:left left :right right})))))

(defn parse-gsettings-font
  "Extracts the font family name from a GNOME Pango font description such as
  `'Adwaita Sans 11'` or `'Cantarell Regular 11'`."
  [raw]
  (when-let [cleaned (not-empty (strip-gsettings-quotes raw))]
    (let [without-size (-> cleaned
                           (string/replace #"\s+\d+(?:\.\d+)?$" "")
                           (string/trim))
          tokens (if (string/blank? without-size)
                   []
                   (string/split without-size #"\s+"))
          family-tokens (loop [ts (vec tokens)]
                          (if (and (> (count ts) 1)
                                   (contains? pango-font-style-tokens
                                              (string/lower-case (peek ts))))
                            (recur (pop ts))
                            ts))]
      (not-empty (string/join " " family-tokens)))))

(defn parse-gsettings-accent-color
  "Parses `gsettings get org.gnome.desktop.interface accent-color` into one of
  the 9 official GNOME accent color names or nil."
  [raw]
  (when-let [cleaned (some-> raw strip-gsettings-quotes string/lower-case not-empty)]
    (when (contains? gnome-accent-palettes cleaned)
      cleaned)))

(defn- valid-unit-float?
  [n]
  (and (number? n) (js/Number.isFinite n) (<= 0.0 n 1.0)))

(defn- parse-portal-uint32
  [raw key-name]
  (when (string? raw)
    (let [pattern (js/RegExp. (str "'" key-name "'\\s*:\\s*<(?:uint32\\s+)?(\\d+)>"))]
      (when-let [m (.match raw pattern)]
        (js/parseInt (aget m 1) 10)))))

(defn- parse-portal-accent-rgb
  [raw]
  (when (string? raw)
    (let [pattern #"'accent-color'\s*:\s*<\(\s*([-+]?\d+(?:\.\d+)?(?:[eE][-+]?\d+)?)\s*,\s*([-+]?\d+(?:\.\d+)?(?:[eE][-+]?\d+)?)\s*,\s*([-+]?\d+(?:\.\d+)?(?:[eE][-+]?\d+)?)\s*\)>"]
      (when-let [[_ rs gs bs] (re-find pattern raw)]
        (let [r (js/parseFloat rs)
              g (js/parseFloat gs)
              b (js/parseFloat bs)]
          (when (and (valid-unit-float? r)
                     (valid-unit-float? g)
                     (valid-unit-float? b))
            [r g b]))))))

(defn- parse-portal-string
  [raw key-name]
  (when (string? raw)
    (let [pattern (js/RegExp. (str "'" key-name "'\\s*:\\s*<'([^']*)'>"))]
      (when-let [m (.match raw pattern)]
        (aget m 1)))))

(defn- parse-portal-bool
  [raw key-name]
  (when (string? raw)
    (let [pattern (js/RegExp. (str "'" key-name "'\\s*:\\s*<(true|false)>"))]
      (when-let [m (.match raw pattern)]
        (= "true" (aget m 1))))))

(defn parse-gsettings-bool
  "Parses a gsettings boolean output (`true` / `false`) into a boolean or nil."
  [raw]
  (when-let [cleaned (some-> raw strip-gsettings-quotes string/lower-case not-empty)]
    (case cleaned
      "true" true
      "false" false
      nil)))

(defn parse-portal-appearance
  "Parses `gdbus call ... org.freedesktop.portal.Settings.ReadAll` GVariant
  output covering `org.freedesktop.appearance`,
  `org.gnome.desktop.wm.preferences`, and `org.gnome.desktop.interface`."
  [raw]
  (if (or (not (string? raw)) (string/blank? raw))
    {:accent-rgb nil
     :accent-name nil
     :button-layout-raw nil
     :icon-theme-raw nil
     :ui-font-raw nil
     :mono-font-raw nil
     :enable-animations nil
     :contrast nil
     :reduced-motion nil
     :color-scheme nil}
    {:accent-rgb (parse-portal-accent-rgb raw)
     :accent-name (parse-gsettings-accent-color (parse-portal-string raw "accent-color"))
     :button-layout-raw (not-empty (parse-portal-string raw "button-layout"))
     :icon-theme-raw (not-empty (parse-portal-string raw "icon-theme"))
     :ui-font-raw (not-empty (parse-portal-string raw "font-name"))
     :mono-font-raw (not-empty (parse-portal-string raw "monospace-font-name"))
     :enable-animations (parse-portal-bool raw "enable-animations")
     :contrast (parse-portal-uint32 raw "contrast")
     :reduced-motion (parse-portal-uint32 raw "reduced-motion")
     :color-scheme (parse-portal-uint32 raw "color-scheme")}))

(defn sanitize-icon-theme-name
  "Normalizes a Freedesktop icon theme name, rejecting path separators or
  traversal segments."
  [raw]
  (when-let [cleaned (some-> raw strip-gsettings-quotes string/trim not-empty)]
    (when (and (not (string/includes? cleaned "/"))
               (not (string/includes? cleaned "\\"))
               (not (string/includes? cleaned ".."))
               (not= cleaned "."))
      cleaned)))

(defn parse-index-theme-inherits
  "Extracts the `Inherits=` theme list from the `[Icon Theme]` section of an
  `index.theme` file."
  [content]
  (if (or (not (string? content)) (string/blank? content))
    []
    (loop [lines (string/split-lines content)
           in-section? false]
      (if-let [line (first lines)]
        (let [trimmed (string/trim line)]
          (cond
            (or (string/blank? trimmed) (string/starts-with? trimmed "#"))
            (recur (rest lines) in-section?)

            (string/starts-with? trimmed "[")
            (recur (rest lines) (= trimmed "[Icon Theme]"))

            (and in-section? (re-find #"^Inherits\s*=" trimmed))
            (let [rhs (second (string/split trimmed #"=" 2))]
              (->> (string/split (or rhs "") #",")
                   (keep sanitize-icon-theme-name)
                   (distinct)
                   (vec)))

            :else
            (recur (rest lines) in-section?)))
        []))))

(defn resolve-icon-theme-chain
  "Resolves the ordered icon theme fallback chain starting from `root-theme`,
  recursively expanding `Inherits` from `index.theme` and appending `Adwaita`
  and `hicolor` fallbacks without duplicates or cycles."
  [root-theme read-index-theme-fn]
  (let [initial (some-> root-theme sanitize-icon-theme-name)
        queue (cond-> [] initial (conj initial))]
    (loop [pending queue
           visited #{}
           result []]
      (if (or (empty? pending) (>= (count result) max-icon-theme-chain))
        (let [final-fallbacks (remove visited ["Adwaita" "hicolor"])]
          (vec (take max-icon-theme-chain (concat result final-fallbacks))))
        (let [theme (first pending)
              more (subvec pending 1)]
          (if (contains? visited theme)
            (recur more visited result)
            (let [inherits (when (fn? read-index-theme-fn)
                             (some-> (read-index-theme-fn theme)
                                     parse-index-theme-inherits))
                  next-pending (into more (remove visited inherits))]
              (recur next-pending
                     (conj visited theme)
                     (conj result theme)))))))))

(defn svg->data-uri
  "Validates a symbolic SVG string and encodes it as a safe
  `data:image/svg+xml;utf8,...` URI suitable for CSS `mask-image`."
  [svg-text]
  (when (and (string? svg-text)
             (not (string/blank? svg-text))
             (<= (count svg-text) max-svg-chars))
    (let [trimmed (string/trim svg-text)
          lower (string/lower-case trimmed)]
      (when (and (string/includes? lower "<svg")
                 (string/includes? lower "</svg>")
                 (not (string/includes? lower "<script"))
                 (not (string/includes? lower "javascript:")))
        (str "data:image/svg+xml;utf8," (js/encodeURIComponent trimmed))))))

(defn standard-icon-dirs
  "Returns standard XDG Linux icon theme directories in lookup priority order."
  ([]
   (standard-icon-dirs (try (.homedir os) (catch :default _ nil))))
  ([home-dir]
   (cond-> []
     (not (string/blank? home-dir))
     (into [(node-path/join home-dir ".local" "share" "icons")
            (node-path/join home-dir ".icons")])
     true
     (into ["/usr/local/share/icons"
            "/usr/share/icons"]))))

(defn- safe-read-utf8
  [file-path]
  (try
    (when (fs/existsSync file-path)
      (let [stat (fs/statSync file-path)]
        (when (and (.isFile stat) (<= (.-size stat) max-svg-chars))
          (fs/readFileSync file-path "utf8"))))
    (catch :default _ nil)))

(defn find-window-control-icons
  "Finds and encodes the 4 GNOME window control symbolic SVGs for `icon-theme`
  using injectable filesystem callbacks for pure testing."
  [{:keys [icon-theme icon-dirs read-file-fn path-join-fn]}]
  (let [join (or path-join-fn node-path/join)
        read-file (or read-file-fn safe-read-utf8)
        dirs (or icon-dirs (standard-icon-dirs))
        read-index-theme (fn [theme]
                           (some (fn [dir]
                                   (read-file (join dir theme "index.theme")))
                                 dirs))
        theme-chain (resolve-icon-theme-chain icon-theme read-index-theme)]
    (reduce-kv
     (fn [acc k filename]
       (if-let [uri (some (fn [theme]
                            (some (fn [dir]
                                    (some (fn [subdir]
                                            (some-> (read-file (join dir theme subdir filename))
                                                    svg->data-uri))
                                          icon-theme-subdirs))
                                  dirs))
                          theme-chain)]
         (assoc acc k uri)
         acc))
     {}
     window-control-icon-filenames)))

(defn- clamp
  [v lo hi]
  (max lo (min hi v)))

(defn- rgb->hsl
  "Converts unit RGB [0..1] into [h (0..360) s (0..100) l (0..100)]."
  [[r g b]]
  (let [mx (max r g b)
        mn (min r g b)
        d (- mx mn)
        l (/ (+ mx mn) 2.0)
        s (if (zero? d)
            0.0
            (/ d (- 1.0 (js/Math.abs (- (* 2.0 l) 1.0)))))
        h (cond
            (zero? d) 0.0
            (== mx r) (* 60.0 (mod (/ (- g b) d) 6.0))
            (== mx g) (* 60.0 (+ (/ (- b r) d) 2.0))
            :else (* 60.0 (+ (/ (- r g) d) 4.0)))
        h (if (neg? h) (+ h 360.0) h)]
    [h (* s 100.0) (* l 100.0)]))

(defn- hsl->rgb
  "Converts [h (0..360) s (0..100) l (0..100)] into unit RGB [0..1]."
  [[h s l]]
  (let [h (mod h 360.0)
        s (/ (clamp s 0.0 100.0) 100.0)
        l (/ (clamp l 0.0 100.0) 100.0)
        c (* (- 1.0 (js/Math.abs (- (* 2.0 l) 1.0))) s)
        x (* c (- 1.0 (js/Math.abs (- (mod (/ h 60.0) 2.0) 1.0))))
        m (- l (/ c 2.0))
        [r1 g1 b1] (cond
                     (< h 60.0)  [c x 0.0]
                     (< h 120.0) [x c 0.0]
                     (< h 180.0) [0.0 c x]
                     (< h 240.0) [0.0 x c]
                     (< h 300.0) [x 0.0 c]
                     :else       [c 0.0 x])]
    [(+ r1 m) (+ g1 m) (+ b1 m)]))

(defn- unit->byte
  [v]
  (js/Math.round (* (clamp v 0.0 1.0) 255.0)))

(defn- byte->hex2
  [b]
  (let [s (.toString b 16)]
    (if (= 1 (count s)) (str "0" s) s)))

(defn- rgb->hex
  [[r g b]]
  (str "#"
       (byte->hex2 (unit->byte r))
       (byte->hex2 (unit->byte g))
       (byte->hex2 (unit->byte b))))

(defn- rgb->rgba-str
  [[r g b] alpha]
  (str "rgba(" (unit->byte r) ", " (unit->byte g) ", " (unit->byte b) ", " alpha ")"))

(defn- srgb-linearize
  [c]
  (if (<= c 0.03928)
    (/ c 12.92)
    (js/Math.pow (/ (+ c 0.055) 1.055) 2.4)))

(defn- relative-luminance
  [[r g b]]
  (+ (* 0.2126 (srgb-linearize r))
     (* 0.7152 (srgb-linearize g))
     (* 0.0722 (srgb-linearize b))))

(defn- match-official-accent-rgb
  [[r g b]]
  (some (fn [[_ palette]]
          (let [[pal-r pal-g pal-b] (:rgb palette)]
            (when (and (<= (js/Math.abs (- r pal-r)) 0.025)
                       (<= (js/Math.abs (- g pal-g)) 0.025)
                       (<= (js/Math.abs (- b pal-b)) 0.025))
              (dissoc palette :rgb))))
        gnome-accent-palettes))

(defn custom-rgb->accent-palette
  "Builds an accessible Light/Dark libadwaita accent palette from a Portal
  unit RGB triple [r g b] in [0.0, 1.0]."
  [rgb]
  (when (and (vector? rgb) (= 3 (count rgb)) (every? valid-unit-float? rgb))
    (or (match-official-accent-rgb rgb)
        (let [[h s l] (rgb->hsl rgb)
              h-round (js/Math.round h)
              s-clamped (clamp s 16.0 95.0)
              s-round (js/Math.round s-clamped)
              bg-l (clamp l 34.0 56.0)
              bg-rgb (hsl->rgb [h s-clamped bg-l])
              light-fg-l (clamp l 28.0 42.0)
              light-fg-rgb (hsl->rgb [h s-clamped light-fg-l])
              light-hover-rgb (hsl->rgb [h s-clamped (max 20.0 (- light-fg-l 8.0))])
              dark-fg-l (clamp l 68.0 78.0)
              dark-fg-rgb (hsl->rgb [h (min 92.0 (+ s-clamped 6.0)) dark-fg-l])
              dark-hover-rgb (hsl->rgb [h (min 95.0 (+ s-clamped 6.0)) (min 88.0 (+ dark-fg-l 8.0))])
              primary-fg (if (> (relative-luminance bg-rgb) 0.36)
                           "0 0% 10%"
                           "0 0% 100%")]
          {:name "custom"
           :bg (rgb->hex bg-rgb)
           :bg-hsl (str h-round " " s-round "% " (js/Math.round bg-l) "%")
           :primary-fg primary-fg
           :light {:fg (rgb->hex light-fg-rgb)
                   :hover (rgb->hex light-hover-rgb)
                   :soft (rgb->rgba-str bg-rgb 0.14)
                   :ring (rgb->rgba-str bg-rgb 0.45)}
           :dark {:fg (rgb->hex dark-fg-rgb)
                  :hover (rgb->hex dark-hover-rgb)
                  :soft (rgb->rgba-str dark-fg-rgb 0.16)
                  :ring (rgb->rgba-str dark-fg-rgb 0.45)}}))))

(defn resolve-accent-palette
  "Resolves a libadwaita accent palette from an optional GNOME accent name
  and/or XDG Desktop Portal unit RGB triple."
  [{:keys [accent-name accent-rgb]}]
  (or (when-let [palette (get gnome-accent-palettes accent-name)]
        (dissoc palette :rgb))
      (custom-rgb->accent-palette accent-rgb)))

(def ^:private min-native-csd-rounded-electron-major 43)

(defn electron-major-version
  "Parses the major version integer from an Electron version string such as
  \"42.11.16\" or \"43.10.1\", returning nil when absent or malformed."
  ([]
   (electron-major-version (some-> js/process .-versions .-electron)))
  ([version-str]
   (when (and (string? version-str) (not (string/blank? version-str)))
     (when-let [[_ major] (re-find #"^(\d+)" (string/trim version-str))]
       (js/parseInt major 10)))))

(defn native-linux-csd-rounded-shadow?
  "Returns true on Electron 43+ where ElectronFrameViewLinux natively draws
  four-corner rounded clipping and Wayland CSD drop shadows on opaque frameless
  windows (electron/electron#51459)."
  ([]
   (native-linux-csd-rounded-shadow? (electron-major-version)))
  ([major-version]
   (boolean (and (number? major-version)
                 (>= major-version min-native-csd-rounded-electron-major)))))

(defn effective-platform-style
  "Resolves the active Linux platform style id (e.g. \"adwaita\") or nil.
  `configured` nil auto-enables when the detected desktop profile sets
  `:auto-enable? true`; explicit true/false overrides auto-detection."
  [{:keys [platform configured] family :desktop-family}]
  (when (= platform "linux")
    (let [profile (desktop-profile family)]
      (cond
        (false? configured) nil
        (true? configured) (or (:style-id profile) "adwaita")
        (and (nil? configured) (:auto-enable? profile)) (:style-id profile)
        :else nil))))

(defn csd-rounding-mode
  "Determines the Linux CSD rounded-corner rendering strategy:
  - `:none` when Linux/CSD style is disabled, native titlebar is enabled, or
    Electron < 43 is running on a non-GNOME X11 session (avoiding black
    transparent-window artifacts when no compositor is present).
  - `:native` on Electron 43+ where ElectronFrameViewLinux natively renders
    four-corner rounding and Wayland CSD drop shadows on opaque windows.
  - `:css-transparent` on Electron < 43 under Wayland or GNOME (Mutter
    compositor) where transparent CSS rounded corners are safe."
  [{:keys [linux? platform-style native-titlebar? native-csd-rounded-shadow?]
    sess-type :session-type
    family :desktop-family}]
  (cond
    (or (not linux?) (not platform-style) native-titlebar?) :none
    native-csd-rounded-shadow? :native
    (or (= sess-type "wayland") (= family :gnome)) :css-transparent
    :else :none))

(defn initial-window-background-color
  "Returns the initial BrowserWindow background color. Uses fully transparent
  ARGB when transparent CSD corners are active; otherwise matches Logseq's
  official dark/light background to avoid startup flash."
  [{:keys [dark? transparent?]}]
  (cond
    transparent? "#00000000"
    dark? "#002b36"
    :else "#fff"))

(defn- <exec-stdout
  [cmd args]
  (p/create
   (fn [resolve _reject]
     (try
       (.execFile child-process
                  cmd
                  (clj->js args)
                  #js {:timeout cmd-timeout-ms
                       :windowsHide true
                       :encoding "utf8"}
                  (fn [err stdout _stderr]
                    (if (or err (string/blank? stdout))
                      (resolve nil)
                      (resolve (string/trim stdout)))))
       (catch :default _
         (resolve nil))))))

(defn- resolve-system-cmd
  "Prefers `/usr/bin/<cmd>` on Linux when present so system dconf/gsettings
  backends are not shadowed by alternative package-manager builds (e.g.
  Homebrew glib compiled without dconf)."
  [cmd]
  (let [sys-path (str "/usr/bin/" cmd)]
    (if (try (fs/existsSync sys-path) (catch :default _ false))
      sys-path
      cmd)))

(defn <gsettings-get
  "Asynchronously runs `gsettings get <schema> <key>` with timeout protection.
  Resolves to stdout string or nil on failure/timeout."
  [schema key]
  (<exec-stdout (resolve-system-cmd "gsettings") ["get" schema key]))

(defn <portal-read-appearance
  "Asynchronously reads desktop appearance and window-manager settings via XDG
  Desktop Portal. Resolves to raw GVariant stdout or nil on failure/timeout."
  ([]
   (<portal-read-appearance (get-in desktop-profiles [:gnome :portal-namespaces])))
  ([namespaces]
   (let [ns-list (or (seq namespaces) ["org.freedesktop.appearance"])
         gvariant-arg (str "[" (string/join ", " (map #(str "'" % "'") ns-list)) "]")]
     (<exec-stdout (resolve-system-cmd "gdbus")
                   ["call" "--session"
                    "--dest" "org.freedesktop.portal.Desktop"
                    "--object-path" "/org/freedesktop/portal/desktop"
                    "--method" "org.freedesktop.portal.Settings.ReadAll"
                    gvariant-arg]))))

(defn <detect-desktop-env!
  "Detects Linux desktop environment details asynchronously without native addons.
  Prefers XDG Desktop Portal values (immune to PATH/sandbox gsettings issues)
  and falls back to gsettings when Portal keys are unavailable."
  ([]
   (<detect-desktop-env! (.-platform js/process)
                         (current-env-map)
                         <gsettings-get
                         <portal-read-appearance
                         #(find-window-control-icons {:icon-theme %})
                         (some-> js/process .-versions .-electron)))
  ([platform env-map gsettings-get-fn]
   (<detect-desktop-env! platform env-map gsettings-get-fn (fn [_] (p/resolved nil)) (fn [_] {}) nil))
  ([platform env-map gsettings-get-fn portal-read-fn]
   (<detect-desktop-env! platform env-map gsettings-get-fn portal-read-fn (fn [_] {}) nil))
  ([platform env-map gsettings-get-fn portal-read-fn load-icons-fn]
   (<detect-desktop-env! platform env-map gsettings-get-fn portal-read-fn load-icons-fn (some-> js/process .-versions .-electron)))
  ([platform env-map gsettings-get-fn portal-read-fn load-icons-fn electron-version]
   (let [family (desktop-family platform env-map)
         profile (desktop-profile family)
         gnome? (= :gnome family)
         sess-type (session-type platform env-map)
         native-csd-rounded? (and (= platform "linux")
                                  (native-linux-csd-rounded-shadow?
                                   (electron-major-version electron-version)))]
     (if-not profile
       (p/resolved {:desktop-family family
                    :gnome? false
                    :style-id nil
                    :auto-enable? false
                    :session-type sess-type
                    :native-csd-rounded-shadow? native-csd-rounded?
                    :button-layout nil
                    :icon-theme nil
                    :window-control-icons nil
                    :ui-font nil
                    :mono-font nil
                    :accent-color nil
                    :high-contrast? false
                    :reduced-motion? false})
       (p/let [portal-raw (portal-read-fn (:portal-namespaces profile))
               portal (parse-portal-appearance portal-raw)
               [layout-fallback icon-theme-fallback ui-font-fallback mono-font-fallback accent-fallback enable-animations-fallback]
               (p/all [(if (:button-layout-raw portal)
                         (p/resolved (:button-layout-raw portal))
                         (gsettings-get-fn "org.gnome.desktop.wm.preferences" "button-layout"))
                       (if (:icon-theme-raw portal)
                         (p/resolved (:icon-theme-raw portal))
                         (gsettings-get-fn "org.gnome.desktop.interface" "icon-theme"))
                       (if (:ui-font-raw portal)
                         (p/resolved (:ui-font-raw portal))
                         (gsettings-get-fn "org.gnome.desktop.interface" "font-name"))
                       (if (:mono-font-raw portal)
                         (p/resolved (:mono-font-raw portal))
                         (gsettings-get-fn "org.gnome.desktop.interface" "monospace-font-name"))
                       (if (:accent-name portal)
                         (p/resolved (:accent-name portal))
                         (gsettings-get-fn "org.gnome.desktop.interface" "accent-color"))
                       (if (or (some? (:reduced-motion portal))
                               (boolean? (:enable-animations portal)))
                         (p/resolved nil)
                         (gsettings-get-fn "org.gnome.desktop.interface" "enable-animations"))])
               icon-theme (sanitize-icon-theme-name icon-theme-fallback)
               icons (when (fn? load-icons-fn)
                       (not-empty (load-icons-fn icon-theme)))
               accent-name (or (:accent-name portal)
                               (parse-gsettings-accent-color accent-fallback))
               accent-palette (resolve-accent-palette
                               {:accent-name accent-name
                                :accent-rgb (:accent-rgb portal)})
               enable-animations (if (boolean? (:enable-animations portal))
                                   (:enable-animations portal)
                                   (parse-gsettings-bool enable-animations-fallback))
               reduced-motion? (cond
                                 (some? (:reduced-motion portal)) (= 1 (:reduced-motion portal))
                                 (boolean? enable-animations) (false? enable-animations)
                                 :else false)]
         {:desktop-family family
          :gnome? gnome?
          :style-id (:style-id profile)
          :auto-enable? (boolean (:auto-enable? profile))
          :session-type sess-type
          :native-csd-rounded-shadow? native-csd-rounded?
          :button-layout (parse-button-layout layout-fallback)
          :icon-theme icon-theme
          :window-control-icons icons
          :ui-font (parse-gsettings-font ui-font-fallback)
          :mono-font (parse-gsettings-font mono-font-fallback)
          :accent-color accent-palette
          :high-contrast? (= 1 (:contrast portal))
          :reduced-motion? reduced-motion?})))))

(def ^:private max-watcher-line-buffer-bytes 65536)

(defn consume-stdout-lines
  "Appends `chunk` to `buffer`, returning `[complete-lines next-buffer]`.
  Caps `next-buffer` length to avoid unbounded memory growth on streams
  without newlines."
  [buffer chunk]
  (let [combined (str (or buffer "") (or chunk ""))
        parts (string/split combined #"\r?\n" -1)
        complete (vec (butlast parts))
        remainder (peek parts)
        bounded (if (> (count remainder) max-watcher-line-buffer-bytes)
                  (subs remainder (- (count remainder) max-watcher-line-buffer-bytes))
                  remainder)]
    [complete bounded]))

(defn portal-setting-changed-line?
  "Returns true when a `gdbus monitor` stdout line reports a Portal
  SettingChanged signal relevant to desktop appearance or window layout."
  ([line]
   (portal-setting-changed-line?
    line
    (get-in desktop-profiles [:gnome :watch-portal-namespaces])))
  ([line watch-namespaces]
   (and (string? line)
        (string/includes? line "SettingChanged")
        (boolean (some #(string/includes? line %) watch-namespaces)))))

(defonce ^:private *watcher-state (atom nil))

(defn stop-appearance-watcher!
  "Stops any running Portal appearance monitor child process cleanly."
  []
  (when-let [{:keys [proc timer]} @*watcher-state]
    (reset! *watcher-state nil)
    (when @timer
      (js/clearTimeout @timer)
      (reset! timer nil))
    (when proc
      (try
        (when-not (.-killed ^js proc)
          (.kill ^js proc "SIGTERM"))
        (catch :default _ nil))))
  nil)

(defn start-appearance-watcher!
  "Starts a supervised `gdbus monitor` process on Linux sessions with a
  registered desktop profile to trigger `on-change-fn` (debounced) whenever
  Portal appearance settings change. Returns a teardown function."
  ([on-change-fn]
   (start-appearance-watcher! (.-platform js/process) (current-env-map) on-change-fn))
  ([platform env-map on-change-fn]
   (start-appearance-watcher!
    platform
    env-map
    on-change-fn
    (fn []
      (.spawn child-process
              (resolve-system-cmd "gdbus")
              #js ["monitor" "--session"
                   "--dest" "org.freedesktop.portal.Desktop"
                   "--object-path" "/org/freedesktop/portal/desktop"]
              #js {:stdio #js ["ignore" "pipe" "ignore"]
                   :windowsHide true}))))
  ([platform env-map on-change-fn spawn-fn]
   (stop-appearance-watcher!)
   (let [profile (desktop-profile (desktop-family platform env-map))
         watch-namespaces (:watch-portal-namespaces profile)]
     (if-not (and (fn? on-change-fn) (seq watch-namespaces))
       (fn [] nil)
       (let [timer (atom nil)
             line-buf (atom "")
             clear-timer! (fn []
                            (when @timer
                              (js/clearTimeout @timer)
                              (reset! timer nil)))
             schedule-change! (fn []
                                (clear-timer!)
                                (reset! timer
                                        (js/setTimeout
                                         (fn []
                                           (reset! timer nil)
                                           (on-change-fn))
                                         watcher-debounce-ms)))
             proc (try (spawn-fn) (catch :default _ nil))]
         (if-not proc
           (fn [] nil)
           (do
             (reset! *watcher-state {:proc proc :timer timer})
             (when-let [^js stdout (.-stdout ^js proc)]
               (.on stdout "data"
                    (fn [chunk]
                      (let [[lines next-buf] (consume-stdout-lines @line-buf (str chunk))]
                        (reset! line-buf next-buf)
                        (when (some #(portal-setting-changed-line? % watch-namespaces) lines)
                          (schedule-change!))))))
             (.on ^js proc "error"
                  (fn [_]
                    (when (= proc (:proc @*watcher-state))
                      (stop-appearance-watcher!))))
             (.on ^js proc "exit"
                  (fn [_ _]
                    (clear-timer!)
                    (when (= proc (:proc @*watcher-state))
                      (reset! *watcher-state nil))))
             stop-appearance-watcher!)))))))
