(ns frontend.date.nlp
  "Locale-aware natural-language date parsing for the date picker.

  `parse` combines three sources and keeps the candidate that covers the most
  of the input; on a tie the earlier source wins:
  1. An exact, case-insensitive match against the UI locale's translated
     `:date.nlp/*` suggestion labels; the English original of the label is
     parsed with the English parser.
  2. The chrono-node parser for the UI locale, when one is registered in
     `locales`. Its `:week-weekdays` readings (上周一, 先週の月曜日) come
     before the labels instead: the English reading of \"Last Monday\" is
     the closest past Monday, not last week's.
  3. The English parser. It is always tried, so English works in every UI
     language.

  English adds holidays, \"end/start of week|month|year\", \"day after
  tomorrow\", \"2 weeks from today\", \"friday next week\" and calendar month
  steps (Jan 31 + 1 month = Feb 28) on top of chrono's casual parser. In
  every language with a config, bare weekdays resolve to the upcoming one.

  Adding a language means adding an entry to `locales`, keyed by its
  `frontend.dicts/dicts` keyword:
   - `:chrono-path` is the path to a chrono-node parser, e.g. [\"fr\" \"casual\"].
     `:little-endian? true` builds it day-first instead (e.g. Italian 3/4).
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
     - `:offsets` (English) configures \"in 3 months\", \"2 weeks from
       today\", \"a year ago\" and \"next month\"; see `en-offsets`.
     - `:weekdays` + `:weeks` (English) read \"friday next week\" in the
       user's week.
     - `:week-weekdays` reads week-relative weekdays in languages written
       without spaces (上周一, 先週の月曜日): {:weeks {word offset}
       :week-suffix regex :weekdays {word js-weekday} :weekday-suffix regex
       :week-starts-on js-weekday}; see `zh-week-weekdays`.
     - `:weekday-modifiers` lists the words that make a weekday relative
       (this/next/last); `:weekday-modifier-chars` does the same for
       languages written without spaces (e.g. \"上下这本\"). A weekday
       without a modifier moves to its upcoming occurrence.
     - `:refiners` adds chrono refiners, e.g. to correct a chrono quirk.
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

(defn- add-months
  "Moves `months` calendar months, clamping the day to the target month's
  length (Jan 31 + 1 month = Feb 28)."
  [^js date months]
  (let [year (.getFullYear date)
        month (+ (inc (.getMonth date)) months)
        last-day (.getDate (local-date year (inc month) 0))]
    (local-date year month (min (.getDate date) last-day))))

(defn- local-noon
  [^js date]
  (js/Date. (.getFullYear date) (.getMonth date) (.getDate date) 12 0 0))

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
        (for [[boundary-word boundary] {"end" :end "start" :start "beginning" :start
                                        "first day" :start "last day" :end}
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

(def ^:private en-weekdays
  {"sunday" 0 "sun" 0 "monday" 1 "mon" 1 "tuesday" 2 "tue" 2 "tues" 2
   "wednesday" 3 "wed" 3 "thursday" 4 "thu" 4 "thur" 4 "thurs" 4
   "friday" 5 "fri" 5 "saturday" 6 "sat" 6})

(def ^:private en-weeks
  {"this week" 0 "next week" 1 "last week" -1 "past week" -1 "previous week" -1})

(def ^:private en-offsets
  {:units {"day" :day "days" :day "week" :week "weeks" :week
           "month" :month "months" :month "year" :year "years" :year}
   :numbers {"a" 1 "an" 1 "one" 1 "two" 2 "three" 3 "four" 4 "five" 5 "six" 6
             "seven" 7 "eight" 8 "nine" 9 "ten" 10 "eleven" 11 "twelve" 12}
   :in-words ["in" "after"]
   :later-words ["from now" "from today" "later" "hence"]
   :ago-words ["ago"]
   :modifiers {"next" 1 "last" -1 "past" -1 "previous" -1}})

;; Locale-specific refiners

(defn- de-morgen-refiner
  "chrono's German parser reads \"morgen 9 uhr\" (tomorrow at 9) as 21:00, and
  the same for (über)morgen and (vor)gestern followed by an hour.
  Moves such an hour back to the morning unless the text names the
  afternoon or evening, or the hour was written in 24-hour form."
  []
  (let [lead-re #"(?i)^(?:(?:über|ueber)?morgen|(?:vor)?gestern)[\s,]"
        pm-re #"(?i)abend|nachmittag|nacht|\bpm\b|p\.m\."]
    #js {:refine (fn [_ctx ^js results]
                   (doseq [^js result results
                           :let [^js start (.-start result)
                                 text (.-text result)
                                 hour (.get start "hour")]
                           :when (and (re-find lead-re text)
                                      (not (re-find pm-re text))
                                      (.isCertain start "hour")
                                      (not (.isCertain start "meridiem"))
                                      (> hour 12))]
                     (.assign start "hour" (- hour 12))
                     (.assign start "meridiem" 0))
                   results)}))

;; Locale registry

(def ^:private pt-config
  {:chrono-path ["pt" "casual"]
   :prefixes ["em" "no" "na" "para" "até"]
   :weekday-modifiers ["próximo" "proximo" "próxima" "proxima" "passado" "passada"
                       "este" "esta" "último" "ultimo" "última" "ultima" "que vem"]
   :day-offsets {"depois de amanhã" 2 "depois de amanha" 2 "anteontem" -2}})

(def ^:private zh-week-weekdays
  ;; Chinese weekday names count from Monday (星期一 \"day one\" ... 星期日),
  ;; so 上周日 is the Sunday ending last week.
  {:weeks {"上上" -2 "上" -1 "这" 0 "這" 0 "本" 0 "下" 1 "下下" 2}
   :week-suffix "(?:个|個)?(?:周|週|星期|礼拜|禮拜)"
   :weekdays {"一" 1 "二" 2 "三" 3 "四" 4 "五" 5 "六" 6 "日" 0 "天" 0}
   :weekday-suffix ""
   :week-starts-on 1})

(def ^:private ja-week-weekdays
  ;; 今週の日曜日 is the coming Sunday, 来週の日曜日 the one after: Monday weeks.
  {:weeks {"先々週" -2 "先週" -1 "今週" 0 "来週" 1 "再来週" 2}
   :week-suffix "の?"
   :weekdays {"月" 1 "火" 2 "水" 3 "木" 4 "金" 5 "土" 6 "日" 0}
   :weekday-suffix "(?:曜日|曜)"
   :week-starts-on 1})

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
        :offsets en-offsets
        :weekdays en-weekdays
        :weeks en-weeks
        :weekday-modifiers ["this" "next" "last" "past" "previous" "coming"]}
   :de {:chrono-path ["de" "casual"]
        :prefixes ["am" "an" "bis" "für" "zum"]
        :weekday-modifiers ["nächste" "nächsten" "nächster" "nächstes" "naechste" "naechsten"
                            "kommende" "kommenden" "kommender" "letzte" "letzten" "letzter"
                            "vergangene" "vergangenen" "vergangener" "vorige" "vorigen" "voriger"
                            "diese" "diesen" "dieser" "dieses"]
        :refiners [(de-morgen-refiner)]}
   :fr {:chrono-path ["fr" "casual"]
        :prefixes ["le" "pour"]
        :weekday-modifiers ["prochain" "prochaine" "dernier" "dernière" "derniere"
                            "passé" "passée" "passe" "ce" "cet" "cette"]
        :day-offsets {"après-demain" 2 "apres-demain" 2 "après demain" 2 "apres demain" 2
                      "avant-hier" -2 "avant hier" -2}}
   :nl {:chrono-path ["nl" "casual"]
        :prefixes ["op" "tegen" "voor"]
        :weekday-modifiers ["volgende" "vorige" "afgelopen" "deze" "komende" "aanstaande"]
        :day-offsets {"overmorgen" 2 "eergisteren" -2}}
   :es {:chrono-path ["es" "casual"]
        :prefixes ["el" "para" "hasta"]
        :weekday-modifiers ["próximo" "proximo" "próxima" "proxima" "pasado" "pasada"
                            "este" "esta" "último" "ultimo" "última" "ultima" "que viene"]
        :day-offsets {"pasado mañana" 2 "pasado manana" 2 "anteayer" -2 "antier" -2}}
   :it {:chrono-path ["it" "casual"]
        ;; chrono's Italian casual parser reads 3/4 month-first.
        :little-endian? true
        :prefixes ["il" "per" "entro"]
        :weekday-modifiers ["prossimo" "prossima" "scorso" "scorsa" "questo" "questa"
                            "ultimo" "ultima"]
        :day-offsets {"dopodomani" 2 "dopo domani" 2 "altroieri" -2 "l'altro ieri" -2
                      "ieri l'altro" -2}}
   :pt-BR pt-config
   :pt-PT pt-config
   :ru {:chrono-path ["ru" "casual"]
        :prefixes ["на" "в" "во" "к" "до"]
        :weekday-modifiers ["следующий" "следующую" "следующее" "следующей" "прошлый"
                            "прошлую" "прошлое" "прошлой" "этот" "эту" "это" "этой"
                            "будущий" "будущую" "ближайший" "ближайшую"]
        ;; chrono reads "this week" as a Sunday-based week.
        :periods {"на этой неделе" [:start :week 0] "эта неделя" [:start :week 0]}}
   :uk {:chrono-path ["uk" "casual"]
        :prefixes ["на" "в" "у" "до"]
        :weekday-modifiers ["наступний" "наступну" "наступне" "наступного" "минулий"
                            "минулу" "минуле" "минулого" "цей" "цю" "це" "цього"]
        :periods {"на цьому тижні" [:start :week 0] "цього тижня" [:start :week 0]
                  "цей тиждень" [:start :week 0]}}
   :ja {:chrono-path ["ja" "casual"]
        :weekday-modifier-chars "来先今次前"
        :week-weekdays ja-week-weekdays
        :day-offsets {"明後日" 2 "あさって" 2 "一昨日" -2 "おととい" -2}}
   :zh-CN {:chrono-path ["zh" "hans" "casual"]
           :weekday-modifier-chars "上下这這本今来來"
           :week-weekdays zh-week-weekdays}
   :zh-Hant {:chrono-path ["zh" "hant" "casual"]
             :weekday-modifier-chars "上下这這本今来來"
             :week-weekdays zh-week-weekdays}})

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

(def ^:private week-weekday-tag
  "chrono tag on the results of `week-weekday-parser`."
  "logseq/weekWeekday")

(defn- custom-parser
  "chrono parser object for `re`, whose first group must be the `(\\W|^)`
  header used by chrono's built-in parsers. `extract` receives the parsing
  context and the regex match, and returns a local date or nil. Results
  carry `tag` when one is given."
  ([re extract]
   (custom-parser re extract nil))
  ([re extract tag]
   #js {:pattern (fn [_ctx] re)
        :extract (fn [^js ctx ^js match]
                   (when-let [^js date (extract ctx match)]
                     (let [header (aget match 1)
                           ^js result (.createParsingResult ctx
                                                            (+ (.-index match) (count header))
                                                            (subs (aget match 0) (count header))
                                                            #js {:year (.getFullYear date)
                                                                 :month (inc (.getMonth date))
                                                                 :day (.getDate date)})]
                       (when tag (.addTag result tag))
                       result)))}))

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

(defn- weekday-in-week-parser
  "chrono parser for \"friday next week\" / \"next week's friday\": the
  weekday inside the week `offset` weeks away, with weeks starting on the
  user's week start. chrono's own reading ignores the week start."
  [{:keys [on-words weekdays weeks]}]
  (let [weekday-lookup (update-keys weekdays normalize-phrase)
        week-lookup (update-keys weeks normalize-phrase)
        wd (alternation (keys weekdays))
        wk (alternation (keys weeks))
        re (js/RegExp. (str "(\\W|^)" (optional-words on-words)
                            "(?:(" wd ")(?:\\s+of)?\\s+(" wk ")|(" wk ")(?:['’]?s)?\\s+(" wd "))"
                            "(?=\\W|$)")
                       "i")]
    (custom-parser re
                   (fn [^js ctx ^js match]
                     (let [weekday (get weekday-lookup (normalize-phrase (or (aget match 2) (aget match 5))))
                           offset (get week-lookup (normalize-phrase (or (aget match 3) (aget match 4))))
                           week-starts-on (gobj/get (.-option ctx) "weekStartsOn")
                           week-start (period-boundary (ctx-ref-day ctx) week-starts-on [:start :week offset])]
                       (add-days week-start (mod (- weekday week-starts-on) 7)))))))

(defn- week-weekday-parser
  "chrono parser for week-relative weekdays in languages written without
  spaces: 上周一 is the Monday of last week, 先週の月曜日 too. chrono (and the
  English reading of the translated \"Last Monday\" label) give the closest
  past Monday instead, which is this week's from Tuesday on. Its results
  are tagged so that `parse` can rank them above the labels."
  [{{:keys [weeks week-suffix weekdays weekday-suffix week-starts-on]} :week-weekdays}]
  ;; No word boundaries in these languages: the header group is empty.
  (let [re (js/RegExp. (str "()(" (alternation (keys weeks)) ")" week-suffix
                            "(" (alternation (keys weekdays)) ")" weekday-suffix))]
    (custom-parser re
                   (fn [ctx ^js match]
                     (let [offset (get weeks (aget match 2))
                           weekday (get weekdays (aget match 3))
                           week-start (period-boundary (ctx-ref-day ctx) week-starts-on
                                                       [:start :week offset])]
                       (add-days week-start (mod (- weekday week-starts-on) 7))))
                   week-weekday-tag)))

(defn- relative-offset-parser
  "chrono parser for \"in 3 months\", \"2 weeks from today\", \"a year ago\"
  and \"next month\", counted in calendar days and months (Jan 31 + 1 month
  = Feb 28) instead of chrono's fixed-length steps."
  [{:keys [offsets]}]
  (let [{:keys [units numbers in-words later-words ago-words modifiers]} offsets
        unit-lookup (update-keys units normalize-phrase)
        number-lookup (update-keys numbers normalize-phrase)
        modifier-lookup (update-keys modifiers normalize-phrase)
        n (str "\\d{1,3}|" (alternation (keys numbers)))
        u (alternation (keys units))
        re (js/RegExp. (str "(\\W|^)(?:"
                            "(?:" (alternation in-words) ")\\s+(" n ")\\s+(" u ")"
                            "|(" n ")\\s+(" u ")\\s+(?:" (alternation later-words) ")"
                            "|(" n ")\\s+(" u ")\\s+(?:" (alternation ago-words) ")"
                            "|(" (alternation (keys modifiers)) ")\\s+(" u "))"
                            "(?=\\W|$)")
                       "i")
        ->number (fn [s] (or (parse-long s) (get number-lookup (normalize-phrase s))))]
    (custom-parser re
                   (fn [ctx ^js match]
                     (let [[amount unit-text] (cond
                                                (aget match 2) [(->number (aget match 2)) (aget match 3)]
                                                (aget match 4) [(->number (aget match 4)) (aget match 5)]
                                                (aget match 6) [(- (->number (aget match 6))) (aget match 7)]
                                                :else [(get modifier-lookup (normalize-phrase (aget match 8)))
                                                       (aget match 9)])
                           ref-day (ctx-ref-day ctx)]
                       (case (get unit-lookup (normalize-phrase unit-text))
                         :day (add-days ref-day amount)
                         :week (add-days ref-day (* 7 amount))
                         :month (add-months ref-day amount)
                         :year (add-months ref-day (* 12 amount))))))))

(defn- modifier-regex
  "Regex finding a weekday modifier in a matched text: one of `words` as a
  whole word, or one of `modifier-chars` (for languages written without
  spaces)."
  [words modifier-chars]
  (let [parts (cond-> []
                (seq words) (conj (str "(?:^|[^\\p{L}\\p{N}])(?:" (alternation words) ")(?=[^\\p{L}\\p{N}]|$)"))
                (seq modifier-chars) (conj (str "[" modifier-chars "]")))]
    (js/RegExp. (string/join "|" parts) "iu")))

(defn- upcoming-weekday-refiner
  "chrono refiner that moves a weekday without a this/next/last modifier
  forward to its upcoming occurrence (today counts). chrono resolves a bare
  weekday to the closest one, which may be in the past."
  [{:keys [weekday-modifiers weekday-modifier-chars]}]
  (let [modifier-re (modifier-regex weekday-modifiers weekday-modifier-chars)]
    #js {:refine (fn [^js ctx ^js results]
                   (let [today (.getTime (ctx-ref-day ctx))]
                     (doseq [^js result results
                             :let [^js start (.-start result)]
                             :when (and (.isOnlyWeekdayComponent start)
                                        (not (.test modifier-re (.-text result)))
                                        (< (.getTime (start-of-day (.date start))) today))]
                       (let [^js date (add-days (start-of-day (.date start)) 7)]
                         (doto start
                           (.imply "day" (.getDate date))
                           (.imply "month" (inc (.getMonth date)))
                           (.imply "year" (.getFullYear date))))))
                   results)}))

(defn- base-chrono-parser
  [{:keys [chrono-path little-endian?]}]
  (if little-endian?
    (let [^js lang (apply gobj/getValueByKeys chrono (butlast chrono-path))]
      (chrono/Chrono. (.createCasualConfiguration lang true)))
    (let [^js parser (apply gobj/getValueByKeys chrono chrono-path)]
      (.clone parser))))

(defn- build-chrono-parser
  "The locale's chrono parser with the extras its config enables."
  [{:keys [holidays periods day-offsets offsets weekdays weeks week-weekdays
           weekday-modifiers weekday-modifier-chars refiners] :as config}]
  (let [^js parser (base-chrono-parser config)
        parsers (cond-> []
                  holidays (conj (holiday-parser config))
                  periods (conj (period-parser config))
                  day-offsets (conj (day-offset-parser config))
                  offsets (conj (relative-offset-parser config))
                  (and weekdays weeks) (conj (weekday-in-week-parser config))
                  week-weekdays (conj (week-weekday-parser config)))]
    (doseq [custom parsers]
      (.unshift (.-parsers parser) custom))
    (when (or weekday-modifiers weekday-modifier-chars)
      (.push (.-refiners parser) (upcoming-weekday-refiner config)))
    (doseq [refiner refiners]
      (.push (.-refiners parser) refiner))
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

(def ^:private unfinished-word-re
  "A lone trailing letter after a word, e.g. \"next s\": chrono reads it as a
  unit (second) while the user is still typing \"next saturday\". After a
  number it is a unit abbreviation (\"in 2 h\", \"dans 2 h\") and counts."
  (js/RegExp. "\\p{L}\\s+\\p{L}$" "u"))

(defn- invalid-numeric-date?
  "\"2026-13-01\": chrono swaps a month above 12 with the day."
  [text]
  (boolean
   (some (fn [[_ month]] (> (parse-long month) 12))
         (re-seq #"\d{4}[-/.](\d{1,2})[-/.]\d{1,2}" text))))

(defn- weekday-conflict?
  "chrono merges a weekday into the next result (\"monday next month\") and
  keeps that result's date even when it is another weekday."
  [^js start]
  (and (.isCertain start "weekday")
       (not= (.get start "weekday") (.getDay (.date start)))))

(defn- timed?
  "True when the result names a time: an explicit hour, or a part of the day
  (\"tonight\", \"tomorrow morning\"), which chrono only implies. Date-only
  results are parsed from local noon, so their implied hour is 12."
  [^js start]
  (or (.isCertain start "hour")
      (and (some? (.get start "meridiem"))
           (not= 12 (.get start "hour")))))

(defn- result->candidate
  [locale text prefixes ^js result]
  (let [^js start (.-start result)
        index (.-index result)
        matched (.-text result)
        time? (timed? start)
        before (normalize-phrase (subs text 0 index))
        after (subs text (+ index (count matched)))]
    {:date (if time?
             (.date start)
             ;; Calendar fields rather than the instant, so that a zone named
             ;; in the text can't move a date-only result to another day.
             (local-date (.get start "year") (.get start "month") (.get start "day")))
     :time? time?
     :text matched
     :full? (and (some? (re-matches #"[\s.,;:!?]*" after))
                 (or (string/blank? before) (contains? prefixes before))
                 (not (weekday-conflict? start)))
     :locale locale
     :week-weekday? (.has (.tags result) week-weekday-tag)}))

(defn- chrono-candidates
  "Every usable chrono result for `text`, as candidate maps."
  [locale text ref-date week-starts-on]
  (let [{:keys [^js parser prefixes]} (get @locale-parsers locale)
        opts #js {:weekStartsOn week-starts-on}
        certain-hour? (fn [^js result] (.isCertain (.-start result) "hour"))]
    (->> (concat
          ;; Date-only results are counted from local noon so that steps of
          ;; whole days across a DST change land on the right day.
          (remove certain-hour? (.parse parser text (local-noon ref-date) opts))
          (filter certain-hour? (.parse parser text ref-date opts)))
         (remove (fn [^js result]
                   (or (.test unfinished-word-re (.-text result))
                       (invalid-numeric-date? (.-text result)))))
         (mapv #(result->candidate locale text prefixes %)))))

(def ^:private label-keys
  "The `:date.nlp/*` suggestion label keys. When a language uses one label
  for two keys (Indonesian \"Minggu depan\" is both next week and next
  Sunday), the week keys win over the weekday keys."
  (->> (keys (:en dicts/dicts))
       (filter #(= "date.nlp" (namespace %)))
       (sort-by (fn [k]
                  [(if (re-find #"(?:mon|tues|wednes|thurs|fri|satur|sun)day$" (name k)) 1 0)
                   (name k)]))
       vec))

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

(def ^:private max-length
  "Longer input is not a date; it is not parsed (pasted text would stall
  typing)."
  200)

(defn parse
  "Parses natural-language `text` into a local date. Returns nil when nothing
  can be read, else a map:
   {:date   js/Date   ; local date (and time if :time?)
    :time?  boolean   ; true when the text named a time or a part of the day (\"tonight\")
    :text   string    ; the matched substring
    :full?  boolean   ; true when the match covers the whole trimmed input (allowing a leading on/at/by etc.
                      ; and trailing punctuation); callers that commit the date should require it
    :locale keyword}  ; which locale parser produced it (:en for English fallback)
  When :time? is false, :date is local midnight. A translated suggestion label
  match reports the UI locale.

  Options default to the app state: `:ref-date` (now), `:locale` (the UI
  locale) and `:week-starts-on` (JS weekday 0-6, 0 = Sunday)."
  ([text]
   (parse text {}))
  ([text {:keys [ref-date locale week-starts-on]}]
   (let [text (some-> text string/trim)]
     (when-not (or (string/blank? text)
                   (> (count text) max-length))
       (let [ref-date (or ref-date (js/Date.))
             locale (or locale (i18n/preferred-locale))
             week-starts-on (or week-starts-on (mod (inc (state/get-start-of-week)) 7))
             locale-candidates (when (and (not= locale :en) (contains? locales locale))
                                 (chrono-candidates locale text ref-date week-starts-on))
             ;; On a tie the earlier candidate wins. A translated label
             ;; beats chrono's reading in the UI locale (French "Ce lundi"
             ;; is the upcoming Monday, chrono's the closest one), except
             ;; for week-relative weekdays (上周一 is last week's Monday,
             ;; English "last Monday" the closest past one).
             candidates (concat
                         (filter :week-weekday? locale-candidates)
                         (label-candidates locale text ref-date week-starts-on)
                         (remove :week-weekday? locale-candidates)
                         (chrono-candidates :en text ref-date week-starts-on))]
         (when-let [{:keys [time?] :as best} (first (sort-by (fn [{:keys [full?] :as candidate}]
                                                               [(if full? 0 1) (- (count (:text candidate)))])
                                                             candidates))]
           (cond-> (dissoc best :week-weekday?)
             (not time?) (update :date start-of-day))))))))
