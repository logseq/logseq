(ns frontend.date.nlp
  "Locale-aware natural-language date parsing for the date picker.

  `parse` combines three sources and keeps the candidate that covers the most
  of the input:
  1. An exact, case-insensitive match against the UI locale's translated
     `:date.nlp/*` suggestion labels; the English original of the label is
     parsed with the English parser.
  2. The chrono-node parser for the UI locale, when one is registered in
     `locales`.
  3. The English parser. It is always tried, so English works in every UI
     language.

  English adds holidays, \"end/start of week|month|year\", \"day after
  tomorrow\" and upcoming bare weekdays on top of chrono's casual parser.

  Adding a language means adding an entry to `locales`, keyed by its
  `frontend.dicts/dicts` keyword:
   - `:chrono-path` is the path to a chrono-node parser, e.g. [\"fr\" \"casual\"].
   - `:prefixes` lists the words that may come before a match that still
     counts as covering the whole input, e.g. [\"le\" \"pour\"].
   - Optional extras, each enabling one extra parser:
     - `:holidays` is a seq of {:names [...] :date (fn [year] js/Date)}. It
       needs `:holiday-modifiers` (word -> :upcoming|:next|:last) and
       `:holiday-year-words` (words allowed before a year, e.g. \"in\").
       Reuse `fixed-day`, `easter-offset` and `us-thanksgiving`.
     - `:periods` maps phrases to [:start|:end :week|:month|:year offset],
       e.g. {\"fin du mois\" [:end :month 0]}.
     - `:day-offsets` maps phrases to a day offset from today, e.g.
       {\"après-demain\" 2}.
     - `:weekday-modifiers` lists the words that make a weekday relative
       (this/next/last). A weekday without one of them moves to its upcoming
       occurrence.
     - `:on-words` lists the optional words before a custom phrase that are
       included in the match, e.g. [\"on\"].
  In phrases, a space matches any whitespace and an apostrophe is optional
  (straight or typographic).
  Check the new language with a table test in `frontend.date.nlp-test`."
  (:require ["chrono-node" :as chrono]
            [clojure.string :as string]
            [frontend.context.i18n :as i18n]
            [frontend.dicts :as dicts]
            [frontend.state :as state]
            [goog.object :as gobj]))

;; Local calendar math

(defn- local-date
  "Local midnight of `year`-`month`(1-12)-`day`. Out-of-range months and days
  roll over like js/Date, e.g. day 0 is the last day of the previous month."
  [year month day]
  (doto (js/Date. 2000 0 1)
    (.setFullYear year (dec month) day)))

(defn- start-of-day
  [^js date]
  (local-date (.getFullYear date) (inc (.getMonth date)) (.getDate date)))

(defn- add-days
  [^js date days]
  (local-date (.getFullYear date) (inc (.getMonth date)) (+ (.getDate date) days)))

(defn- easter-sunday
  "Gregorian Easter Sunday of `year` as a local date, computed with the
  anonymous Gregorian (Meeus/Jones/Butcher) algorithm."
  [year]
  (let [a (mod year 19)
        b (quot year 100)
        c (mod year 100)
        d (quot b 4)
        e (mod b 4)
        f (quot (+ b 8) 25)
        g (quot (+ (- b f) 1) 3)
        h (mod (+ (* 19 a) (- b d g) 15) 30)
        i (quot c 4)
        k (mod c 4)
        l (mod (- (+ 32 (* 2 e) (* 2 i)) h k) 7)
        m (quot (+ a (* 11 h) (* 22 l)) 451)
        n (+ h l (* -7 m) 114)]
    (local-date year (quot n 31) (inc (mod n 31)))))

(defn- fixed-day
  "Holiday date fn for a fixed `month`(1-12) and `day`."
  [month day]
  (fn [year] (local-date year month day)))

(defn- easter-offset
  "Holiday date fn for the day `days` after Easter Sunday."
  [days]
  (fn [year] (add-days (easter-sunday year) days)))

(defn- us-thanksgiving
  "Fourth Thursday of November."
  [year]
  (let [first-weekday (.getDay (local-date year 11 1))]
    (local-date year 11 (+ 1 (mod (- 4 first-weekday) 7) 21))))

(defn- period-boundary
  "First or last day of the week/month/year containing `ref-day`, shifted by
  `offset` periods. Weeks start on `week-starts-on` (JS weekday, 0 = Sunday)."
  [^js ref-day week-starts-on [boundary unit offset]]
  (let [start? (= boundary :start)
        year (.getFullYear ref-day)
        month (inc (.getMonth ref-day))]
    (case unit
      :week (let [week-start (add-days ref-day (- (* 7 offset)
                                                  (mod (- (.getDay ref-day) week-starts-on) 7)))]
              (if start? week-start (add-days week-start 6)))
      :month (if start?
               (local-date year (+ month offset) 1)
               (local-date year (+ month offset 1) 0))
      :year (if start?
              (local-date (+ year offset) 1 1)
              (local-date (+ year offset) 12 31)))))

(defn- resolve-holiday
  "Date of the holiday computed by `date-fn` (year -> date) for `year`, or,
  without a year, the occurrence relative to `ref-day` in `direction`:
  :upcoming (today counts), :next (strictly after) or :last (strictly before)."
  [date-fn ^js ref-day direction year]
  (if year
    (date-fn year)
    (let [ref-time (.getTime ref-day)
          ref-year (.getFullYear ref-day)
          [years ok?] (case direction
                        :upcoming [[ref-year (inc ref-year)] #(>= % ref-time)]
                        :next [[ref-year (inc ref-year)] #(> % ref-time)]
                        :last [[ref-year (dec ref-year)] #(< % ref-time)])]
      (some (fn [y]
              (let [^js date (date-fn y)]
                (when (ok? (.getTime date)) date)))
            years))))

;; English vocabulary

(def ^:private en-holidays
  [{:names ["christmas" "christmas day" "xmas" "xmas day"] :date (fixed-day 12 25)}
   {:names ["christmas eve" "xmas eve"] :date (fixed-day 12 24)}
   {:names ["boxing day"] :date (fixed-day 12 26)}
   {:names ["new year" "new year's" "new year's day" "new year day"] :date (fixed-day 1 1)}
   {:names ["new year's eve" "new year eve" "nye"] :date (fixed-day 12 31)}
   {:names ["valentine's day" "valentine's" "valentine day" "st valentine's day"
            "st. valentine's day" "saint valentine's day"]
    :date (fixed-day 2 14)}
   {:names ["st patrick's day" "st. patrick's day" "saint patrick's day" "st patrick's"
            "st. patrick's" "saint patrick's" "st paddy's day" "st. paddy's day"]
    :date (fixed-day 3 17)}
   {:names ["halloween"] :date (fixed-day 10 31)}
   {:names ["thanksgiving" "thanksgiving day"] :date us-thanksgiving}
   {:names ["easter" "easter sunday" "easter day"] :date (easter-offset 0)}
   {:names ["good friday"] :date (easter-offset -2)}
   {:names ["easter monday"] :date (easter-offset 1)}
   {:names ["ascension day" "ascension" "ascension thursday"] :date (easter-offset 39)}
   {:names ["pentecost" "pentecost sunday" "whitsun" "whit sunday" "whitsunday"]
    :date (easter-offset 49)}
   {:names ["whit monday" "whitmonday" "pentecost monday"] :date (easter-offset 50)}
   {:names ["ash wednesday"] :date (easter-offset -46)}])

(def ^:private en-periods
  ;; chrono reads "this week" as the start of a Sunday-based week; resolve it
  ;; with the user's week start instead.
  (into {"this week" [:start :week 0]}
        (for [[boundary-word boundary] {"end" :end "start" :start "beginning" :start}
              [modifier-word offset] {"" 0 "the " 0 "this " 0 "next " 1 "last " -1}
              [unit-word unit] {"week" :week "month" :month "year" :year}
              article ["" "the "]]
          [(str article boundary-word " of " modifier-word unit-word)
           [boundary unit offset]])))

(def ^:private en-day-offsets
  {"day after tomorrow" 2
   "the day after tomorrow" 2
   "day before yesterday" -2
   "the day before yesterday" -2})

;; Locale registry

(def ^:private locales
  "UI locale (a `frontend.dicts/dicts` key) -> parser config. See the ns
  docstring for the keys. UI locales without an entry still get the label
  lookup and the English parser."
  {:en {:chrono-path ["en" "casual"]
        :prefixes ["on" "at" "by" "for" "in" "due" "until" "till"]
        :on-words ["on"]
        :holidays en-holidays
        :holiday-modifiers {"this" :upcoming "next" :next "last" :last
                            "past" :last "previous" :last}
        :holiday-year-words ["in" "of"]
        :periods en-periods
        :day-offsets en-day-offsets
        :weekday-modifiers ["this" "next" "last" "past"]}
   :de {:chrono-path ["de" "casual"] :prefixes ["am" "an" "bis" "für" "zum"]}
   :fr {:chrono-path ["fr" "casual"] :prefixes ["le" "pour"]}
   :nl {:chrono-path ["nl" "casual"] :prefixes ["op" "tegen" "voor"]}
   :es {:chrono-path ["es" "casual"] :prefixes ["el" "para" "hasta"]}
   :it {:chrono-path ["it" "casual"] :prefixes ["il" "per" "entro"]}
   :pt-BR {:chrono-path ["pt" "casual"] :prefixes ["em" "no" "na" "para" "até"]}
   :pt-PT {:chrono-path ["pt" "casual"] :prefixes ["em" "no" "na" "para" "até"]}
   :ru {:chrono-path ["ru" "casual"] :prefixes ["на" "в" "во" "к" "до"]}
   :uk {:chrono-path ["uk" "casual"] :prefixes ["на" "в" "у" "до"]}
   :ja {:chrono-path ["ja" "casual"]}
   :zh-CN {:chrono-path ["zh" "hans" "casual"]}
   :zh-Hant {:chrono-path ["zh" "hant" "casual"]}})

;; Custom chrono parsers

(defn- normalize-phrase
  "Lower-cases `s`, drops apostrophes and collapses whitespace so that typed
  text can be looked up in a phrase table."
  [s]
  (-> s
      string/trim
      string/lower-case
      (string/replace #"['’]" "")
      (string/replace #"\s+" " ")))

(defn- phrase->regex-source
  [phrase]
  (-> phrase
      (string/replace #"[.*+?^${}()|\[\]\\]" "\\$&")
      (string/replace #"['’]" "['’]?")
      (string/replace #"\s+" "\\s+")))

(defn- alternation
  "Regex source matching any of `phrases`, longest first so that e.g.
  \"christmas eve\" wins over \"christmas\"."
  [phrases]
  (->> phrases
       (sort-by count >)
       (map phrase->regex-source)
       (string/join "|")))

(defn- optional-words
  "Regex source for an optional leading word from `words`, followed by
  whitespace."
  [words]
  (if (seq words)
    (str "(?:(?:" (alternation words) ")\\s+)?")
    ""))

(defn- custom-parser
  "chrono parser object for `re`, whose first group must be the `(\\W|^)`
  header used by chrono's built-in parsers. `extract` receives the parsing
  context and the regex match, and returns a local date or nil."
  [re extract]
  #js {:pattern (fn [_ctx] re)
       :extract (fn [^js ctx ^js match]
                  (when-let [^js date (extract ctx match)]
                    (let [header (aget match 1)]
                      (.createParsingResult ctx
                                            (+ (.-index match) (count header))
                                            (subs (aget match 0) (count header))
                                            #js {:year (.getFullYear date)
                                                 :month (inc (.getMonth date))
                                                 :day (.getDate date)}))))})

(defn- ctx-ref-day
  "Local midnight of the reference date of chrono parsing context `ctx`."
  [^js ctx]
  (start-of-day (.-refDate ctx)))

(defn- holiday-parser
  "chrono parser for `holidays`, optionally preceded by a modifier word
  (this/next/last) and followed by a year."
  [{:keys [on-words holidays holiday-modifiers holiday-year-words]}]
  (let [by-name (into {}
                      (for [holiday holidays
                            holiday-name (:names holiday)]
                        [(normalize-phrase holiday-name) holiday]))
        modifiers (update-keys holiday-modifiers normalize-phrase)
        re (js/RegExp. (str "(\\W|^)" (optional-words on-words)
                            "(?:(" (alternation (keys holiday-modifiers)) ")\\s+)?"
                            "(" (alternation (mapcat :names holidays)) ")"
                            "(?:(?:\\s*,\\s*|\\s+)(?:(?:" (alternation holiday-year-words) ")\\s+)?(\\d{4}))?"
                            "(?=\\W|$)")
                       "i")]
    (custom-parser re
                   (fn [ctx ^js match]
                     (let [modifier (aget match 2)
                           year (aget match 4)]
                       (resolve-holiday (:date (get by-name (normalize-phrase (aget match 3))))
                                        (ctx-ref-day ctx)
                                        (if modifier (get modifiers (normalize-phrase modifier)) :upcoming)
                                        (some-> year parse-long)))))))

(defn- phrase-parser
  "chrono parser for a table of fixed phrases. `phrases` maps phrase text to a
  value; `resolve-date` is (fn [ctx value]) -> local date."
  [on-words phrases resolve-date]
  (let [lookup (update-keys phrases normalize-phrase)
        re (js/RegExp. (str "(\\W|^)" (optional-words on-words)
                            "(" (alternation (keys phrases)) ")(?=\\W|$)")
                       "i")]
    (custom-parser re
                   (fn [ctx ^js match]
                     (resolve-date ctx (get lookup (normalize-phrase (aget match 2))))))))

(defn- period-parser
  "chrono parser for \"end of next month\"-style phrases."
  [{:keys [on-words periods]}]
  (phrase-parser on-words periods
                 (fn [^js ctx period]
                   (period-boundary (ctx-ref-day ctx) (gobj/get (.-option ctx) "weekStartsOn") period))))

(defn- day-offset-parser
  "chrono parser for \"day after tomorrow\"-style phrases."
  [{:keys [on-words day-offsets]}]
  (phrase-parser on-words day-offsets
                 (fn [ctx days] (add-days (ctx-ref-day ctx) days))))

(defn- upcoming-weekday-refiner
  "chrono refiner that moves a weekday without a this/next/last modifier
  forward to its upcoming occurrence (today counts). chrono resolves a bare
  weekday to the closest one, which may be in the past."
  [{:keys [weekday-modifiers]}]
  (let [modifier-re (js/RegExp. (str "(?:^|\\W)(?:" (alternation weekday-modifiers) ")(?:\\W|$)") "i")]
    #js {:refine (fn [^js ctx ^js results]
                   (let [today (.getTime (ctx-ref-day ctx))]
                     (doseq [^js result results
                             :let [^js start (.-start result)]
                             :when (and (.isOnlyWeekdayComponent start)
                                        (not (.test modifier-re (.-text result)))
                                        (< (.getTime (.date start)) today))]
                       (let [^js date (add-days (start-of-day (.date start)) 7)]
                         (doto start
                           (.imply "day" (.getDate date))
                           (.imply "month" (inc (.getMonth date)))
                           (.imply "year" (.getFullYear date))))))
                   results)}))

(defn- build-chrono-parser
  "Clone of the locale's chrono parser with the extras its config enables."
  [{:keys [chrono-path holidays periods day-offsets weekday-modifiers] :as config}]
  (let [^js parser (.clone (apply gobj/getValueByKeys chrono chrono-path))
        parsers (cond-> []
                  holidays (conj (holiday-parser config))
                  periods (conj (period-parser config))
                  day-offsets (conj (day-offset-parser config)))]
    (doseq [custom parsers]
      (.unshift (.-parsers parser) custom))
    (when weekday-modifiers
      (.push (.-refiners parser) (upcoming-weekday-refiner config)))
    parser))

(def ^:private locale-parsers
  "UI locale -> {:parser chrono-instance :prefixes #{normalized-word}}, built
  on first use."
  (delay
    (update-vals locales
                 (fn [config]
                   {:parser (build-chrono-parser config)
                    :prefixes (set (map normalize-phrase (:prefixes config)))}))))

;; Candidates

(defn- chrono-candidates
  "Every chrono result for `text`, as candidate maps."
  [locale text ref-date week-starts-on]
  (let [{:keys [parser prefixes]} (get @locale-parsers locale)]
    (mapv (fn [^js result]
            (let [^js start (.-start result)
                  index (.-index result)
                  matched (.-text result)
                  before (normalize-phrase (subs text 0 index))]
              {:date (.date start)
               :time? (.isCertain start "hour")
               :text matched
               :full? (and (= (count text) (+ index (count matched)))
                           (or (string/blank? before) (contains? prefixes before)))
               :locale locale}))
          (.parse ^js parser text ref-date #js {:weekStartsOn week-starts-on}))))

(def ^:private label-keys
  "The `:date.nlp/*` suggestion label keys."
  (filterv #(= "date.nlp" (namespace %)) (keys (:en dicts/dicts))))

(defn- label->english
  "English original of the `locale` suggestion label equal to `text`, ignoring
  case."
  [locale text]
  (let [labels (get dicts/dicts locale)
        needle (string/lower-case text)]
    (some (fn [k]
            (when (= needle (some-> (get labels k) string/lower-case))
              (get-in dicts/dicts [:en k])))
          label-keys)))

(defn- label-candidates
  "The English parse of the `locale` suggestion label equal to `text`, as a
  full-coverage candidate (zero or one)."
  [locale text ref-date week-starts-on]
  (when-let [english (label->english locale text)]
    (some-> (first (chrono-candidates :en english ref-date week-starts-on))
            (assoc :text text :full? true :locale locale)
            vector)))

(defn parse
  "Parses natural-language `text` into a local date. Returns nil when nothing
  can be read, else a map:
   {:date   js/Date   ; local date (and time if :time?)
    :time?  boolean   ; true when the text explicitly named a time (chrono isCertain hour)
    :text   string    ; the matched substring
    :full?  boolean   ; true when the match covers the whole trimmed input (allowing a leading on/at/by etc.)
    :locale keyword}  ; which locale parser produced it (:en for English fallback)
  When :time? is false, :date is local midnight. A translated suggestion label
  match reports the UI locale.

  Options default to the app state: `:ref-date` (now), `:locale` (the UI
  locale) and `:week-starts-on` (JS weekday 0-6, 0 = Sunday)."
  ([text]
   (parse text {}))
  ([text {:keys [ref-date locale week-starts-on]}]
   (when-not (string/blank? text)
     (let [text (string/trim text)
           ref-date (or ref-date (js/Date.))
           locale (or locale (i18n/preferred-locale))
           week-starts-on (or week-starts-on (mod (inc (state/get-start-of-week)) 7))
           candidates (concat
                       (label-candidates locale text ref-date week-starts-on)
                       (when (and (not= locale :en) (contains? locales locale))
                         (chrono-candidates locale text ref-date week-starts-on))
                       (chrono-candidates :en text ref-date week-starts-on))]
       (when-let [{:keys [time?] :as best} (first (sort-by (fn [{:keys [full?] :as candidate}]
                                                             [(if full? 0 1) (- (count (:text candidate)))])
                                                           candidates))]
         (cond-> best
           (not time?) (update :date start-of-day)))))))
