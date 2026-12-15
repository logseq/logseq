(ns frontend.date.nlp-test
  (:require [cljs.test :refer [deftest is testing use-fixtures]]
            [frontend.date.nlp :as nlp]
            [frontend.state :as state]))

(use-fixtures :each
  (fn [f]
    (state/set-state! :preferred-language nil)
    (f)
    (state/set-state! :preferred-language nil)))

;; Tue 15 Dec 2026, local time
(def ^:private ref-date (js/Date. 2026 11 15 12 0 0))

(defn- parse
  ([text] (parse text {}))
  ([text opts]
   (nlp/parse text (merge {:ref-date ref-date :locale :en :week-starts-on 0} opts))))

(defn- ymd
  [^js date]
  [(.getFullYear date) (inc (.getMonth date)) (.getDate date)])

(defn- parse-ymd
  [text opts]
  (some-> (parse text opts) :date ymd))

(defn- check-table
  ([cases] (check-table cases {}))
  ([cases opts]
   (doseq [[text expected] cases]
     (testing (pr-str text opts)
       (is (= expected (parse-ymd text opts)))))))

(deftest relative-phrases-test
  (check-table
   [["today" [2026 12 15]]
    ["tomorrow" [2026 12 16]]
    ["yesterday" [2026 12 14]]
    ["next week" [2026 12 22]]
    ["Next Week" [2026 12 22]]
    ["  next week  " [2026 12 22]]
    ["in 3 days" [2026 12 18]]
    ["in 2 weeks" [2026 12 29]]
    ["in 3 months" [2027 3 15]]
    ["in a week" [2026 12 22]]
    ["in two weeks" [2026 12 29]]
    ["3 days ago" [2026 12 12]]
    ["next month" [2027 1 15]]
    ["next year" [2027 12 15]]
    ["next Friday" [2026 12 25]]
    ["this friday" [2026 12 18]]
    ["last monday" [2026 12 14]]
    ["last tuesday" [2026 12 8]]
    ["dec 25" [2026 12 25]]
    ["25 dec" [2026 12 25]]
    ["december 25th" [2026 12 25]]
    ["2027-01-03" [2027 1 3]]
    ["day after tomorrow" [2026 12 17]]
    ["the day after tomorrow" [2026 12 17]]
    ["Day After Tomorrow" [2026 12 17]]
    ["day before yesterday" [2026 12 13]]
    ["the day before yesterday" [2026 12 13]]]))

(deftest relative-offsets-test
  (check-table
   [["2 weeks from today" [2026 12 29]]
    ["10 days from today" [2026 12 25]]
    ["a month from now" [2027 1 15]]
    ["3 months later" [2027 3 15]]
    ["a year ago" [2025 12 15]]
    ["in 2 years" [2028 12 15]]
    ["first day of next month" [2027 1 1]]
    ["the last day of the month" [2026 12 31]]
    ["last day of next month" [2027 1 31]]])
  (testing "calendar month steps clamp to the target month's length"
    (check-table [["next month" [2027 2 28]]
                  ["in 1 month" [2027 2 28]]
                  ["in a month" [2027 2 28]]
                  ["in 13 months" [2028 2 29]]]
                 {:ref-date (js/Date. 2027 0 31 9 0 0)})
    (check-table [["last month" [2027 2 28]]
                  ["next month" [2027 4 30]]]
                 {:ref-date (js/Date. 2027 2 31 9 0 0)})
    (check-table [["next year" [2029 2 28]]
                  ["last year" [2027 2 28]]]
                 {:ref-date (js/Date. 2028 1 29 9 0 0)})))

(deftest weekday-in-week-test
  (testing "weeks start on Monday"
    (check-table [["monday this week" [2026 12 14]]
                  ["monday last week" [2026 12 7]]
                  ["sunday this week" [2026 12 20]]
                  ["next week friday" [2026 12 25]]
                  ["next week's monday" [2026 12 21]]]
                 {:week-starts-on 1}))
  (testing "weeks start on Sunday"
    (check-table [["sunday this week" [2026 12 13]]
                  ["monday this week" [2026 12 14]]
                  ["sunday next week" [2026 12 20]]
                  ["friday of next week" [2026 12 25]]]
                 {:week-starts-on 0})))

(deftest dst-test
  ;; Late evening or just after midnight around a DST change (US Mar 8 and
  ;; Nov 1 2026, EU Mar 29 and Oct 25 2026): whole-day steps stay on the
  ;; calendar day. Holds in every time zone (22:30 on Mar 28 exists even
  ;; where the clocks jump at 23:00, e.g. Greenland).
  (check-table [["in 2 weeks" [2026 3 15]]
                ["in 1 day" [2026 3 2]]
                ["next week" [2026 3 8]]]
               {:ref-date (js/Date. 2026 2 1 23 30 0)})
  (check-table [["in 1 day" [2026 3 8]]
                ["tomorrow" [2026 3 8]]]
               {:ref-date (js/Date. 2026 2 7 23 30 0)})
  (check-table [["next week" [2026 4 4]]
                ["next month" [2026 4 28]]]
               {:ref-date (js/Date. 2026 2 28 22 30 0)})
  (check-table [["in 1 day" [2026 10 26]]]
               {:ref-date (js/Date. 2026 9 25 0 30 0)})
  (check-table [["next week" [2026 11 8]]]
               {:ref-date (js/Date. 2026 10 1 0 30 0)}))

(deftest bare-weekday-moves-forward-test
  (check-table
   [["friday" [2026 12 18]]
    ["on friday" [2026 12 18]]
    ["fri" [2026 12 18]]
    ["monday" [2026 12 21]]
    ["mon" [2026 12 21]]
    ["on Monday" [2026 12 21]]
    ["sunday" [2026 12 20]]
    ["saturday" [2026 12 19]]
    ["tuesday" [2026 12 15]]
    ["weekend" [2026 12 19]]
    ;; modifiers keep chrono semantics
    ["last monday" [2026 12 14]]
    ["past monday" [2026 12 14]]
    ["this monday" [2026 12 21]]
    ["next monday" [2026 12 21]]
    ["friday next week" [2026 12 25]]])
  (let [{:keys [date time?]} (parse "monday 5pm")]
    (is (= [2026 12 21] (ymd date)))
    (is (true? time?))
    (is (= 17 (.getHours date)))))

(deftest period-boundaries-test
  (testing "month and year"
    (check-table
     [["end of month" [2026 12 31]]
      ["end of the month" [2026 12 31]]
      ["the end of the month" [2026 12 31]]
      ["end of this month" [2026 12 31]]
      ["End Of Next Month" [2027 1 31]]
      ["end of last month" [2026 11 30]]
      ["start of the month" [2026 12 1]]
      ["beginning of next month" [2027 1 1]]
      ["end of year" [2026 12 31]]
      ["end of next year" [2027 12 31]]
      ["start of the year" [2026 1 1]]
      ["beginning of next year" [2027 1 1]]]))
  (testing "week starting on Sunday"
    (check-table
     [["end of week" [2026 12 19]]
      ["end of the week" [2026 12 19]]
      ["end of next week" [2026 12 26]]
      ["start of week" [2026 12 13]]
      ["beginning of this week" [2026 12 13]]
      ["start of next week" [2026 12 20]]
      ["end of last week" [2026 12 12]]
      ["this week" [2026 12 13]]]
     {:week-starts-on 0}))
  (testing "week starting on Monday"
    (check-table
     [["end of week" [2026 12 20]]
      ["end of next week" [2026 12 27]]
      ["start of week" [2026 12 14]]
      ["start of next week" [2026 12 21]]
      ["this week" [2026 12 14]]
      ["friday this week" [2026 12 18]]]
     {:week-starts-on 1}))
  (testing "reference day is the last day of the week"
    (check-table
     [["end of week" [2026 12 20]]
      ["start of week" [2026 12 14]]]
     {:week-starts-on 1 :ref-date (js/Date. 2026 11 20 9 0 0)})
    (check-table
     [["end of week" [2026 12 26]]
      ["start of week" [2026 12 20]]]
     {:week-starts-on 0 :ref-date (js/Date. 2026 11 20 9 0 0)}))
  (testing "February"
    (check-table [["end of month" [2028 2 29]]] {:ref-date (js/Date. 2028 1 10)})
    (check-table [["end of month" [2027 2 28]]] {:ref-date (js/Date. 2027 1 10)})
    (check-table [["end of next month" [2028 2 29]]] {:ref-date (js/Date. 2028 0 31)})))

(deftest holidays-test
  (check-table
   [["christmas" [2026 12 25]]
    ["Christmas" [2026 12 25]]
    ["on Christmas" [2026 12 25]]
    ["christmas day" [2026 12 25]]
    ["xmas" [2026 12 25]]
    ["christmas eve" [2026 12 24]]
    ["on Christmas Eve" [2026 12 24]]
    ["boxing day" [2026 12 26]]
    ["new year's eve" [2026 12 31]]
    ["new years eve" [2026 12 31]]
    ["New Year’s Eve" [2026 12 31]]
    ["nye" [2026 12 31]]
    ["new year" [2027 1 1]]
    ["new year's" [2027 1 1]]
    ["new years" [2027 1 1]]
    ["new year's day" [2027 1 1]]
    ["valentine's day" [2027 2 14]]
    ["valentines" [2027 2 14]]
    ["st patrick's day" [2027 3 17]]
    ["st. patrick's day" [2027 3 17]]
    ["saint patricks day" [2027 3 17]]
    ["halloween" [2027 10 31]]
    ["thanksgiving" [2027 11 25]]
    ["easter" [2027 3 28]]
    ["easter sunday" [2027 3 28]]
    ["good friday" [2027 3 26]]
    ["easter monday" [2027 3 29]]
    ["ascension day" [2027 5 6]]
    ["pentecost" [2027 5 16]]
    ["whitsun" [2027 5 16]]
    ["whit monday" [2027 5 17]]
    ["ash wednesday" [2027 2 10]]]))

(deftest holiday-year-and-direction-test
  (testing "explicit year"
    (check-table
     [["christmas 2028" [2028 12 25]]
      ["christmas in 2028" [2028 12 25]]
      ["christmas, 2028" [2028 12 25]]
      ["easter 2026" [2026 4 5]]
      ["halloween 2026" [2026 10 31]]
      ["thanksgiving 2026" [2026 11 26]]
      ["thanksgiving 2027" [2027 11 25]]
      ["thanksgiving 2024" [2024 11 28]]]))
  (testing "next / last"
    (check-table
     [["next christmas" [2026 12 25]]
      ["last christmas" [2025 12 25]]
      ["next easter" [2027 3 28]]
      ["last easter" [2026 4 5]]
      ["last halloween" [2026 10 31]]]))
  (testing "after the holiday it rolls over to next year"
    (check-table
     [["christmas" [2027 12 25]]
      ["christmas eve" [2027 12 24]]
      ["last christmas" [2026 12 25]]
      ["new year's eve" [2026 12 31]]]
     {:ref-date (js/Date. 2026 11 26 12 0 0)}))
  (testing "on the holiday itself, today counts unless next/last"
    (check-table
     [["christmas" [2026 12 25]]
      ["next christmas" [2027 12 25]]
      ["last christmas" [2025 12 25]]]
     {:ref-date (js/Date. 2026 11 25 18 0 0)})))

(deftest easter-years-test
  ;; Checked in node against the Gauss and Oudin algorithms (1583-4099).
  (check-table
   [["easter 2024" [2024 3 31]]
    ["easter 2025" [2025 4 20]]
    ["easter 2026" [2026 4 5]]
    ["easter 2027" [2027 3 28]]
    ["easter 2038" [2038 4 25]]
    ["easter 2100" [2100 3 28]]
    ["easter 2285" [2285 3 22]]
    ["good friday 2025" [2025 4 18]]
    ["easter monday 2025" [2025 4 21]]
    ["ascension day 2025" [2025 5 29]]
    ["pentecost 2025" [2025 6 8]]
    ["ash wednesday 2025" [2025 3 5]]]))

(deftest time-flag-test
  (testing "explicit times are kept"
    (doseq [[text expected-ymd] [["tomorrow at 5pm" [2026 12 16]]
                                 ["in 2 days at 5pm" [2026 12 17]]
                                 ["christmas 5pm" [2026 12 25]]
                                 ["day after tomorrow at 5pm" [2026 12 17]]
                                 ["end of the month at 5pm" [2026 12 31]]]]
      (testing text
        (let [{:keys [date time?]} (parse text)]
          (is (true? time?))
          (is (= expected-ymd (ymd date)))
          (is (= [17 0] [(.getHours date) (.getMinutes date)]))))))
  (testing "a part of the day counts as a time"
    (doseq [[text hour] [["tonight" 22] ["tomorrow evening" 20]
                         ["tomorrow morning" 6] ["this afternoon" 15]]]
      (testing text
        (let [{:keys [date time?]} (parse text)]
          (is (true? time?))
          (is (= hour (.getHours date)))))))
  (testing "dates without a time are local midnight"
    (doseq [text ["tomorrow" "next friday" "dec 25" "christmas" "end of month" "in 3 days"]]
      (testing text
        (let [{:keys [^js date time?]} (parse text)]
          (is (false? time?))
          (is (= [0 0 0 0] [(.getHours date) (.getMinutes date) (.getSeconds date) (.getMilliseconds date)])))))))

(deftest coverage-test
  (is (= {:text "next friday" :full? false :locale :en}
         (select-keys (parse "meeting next friday") [:text :full? :locale])))
  (is (= [2026 12 25] (parse-ymd "meeting next friday" {})))
  (is (= {:text "on Christmas" :full? true}
         (select-keys (parse "on Christmas") [:text :full?])))
  (is (= {:text "friday" :full? true}
         (select-keys (parse "by friday") [:text :full?])))
  (is (= {:text "Next Week" :full? true}
         (select-keys (parse "  Next Week  ") [:text :full?])))
  (is (true? (:full? (parse "tomorrow."))))
  (is (false? (:full? (parse "christmas party"))))
  (is (false? (:full? (parse "2 weeks from tomorrow"))))
  (testing "a weekday that contradicts the date is not a full read"
    (is (false? (:full? (parse "monday next month"))))
    (is (false? (:full? (parse "friday in 2 weeks"))))
    (is (true? (:full? (parse "friday dec 25")))))
  (testing "a unit abbreviation after a number is complete"
    (is (= [2026 12 15 14] (some-> (parse "in 2 h") :date ((juxt #(.getFullYear %) #(inc (.getMonth %)) #(.getDate %) #(.getHours %))))))
    (is (= [2026 12 18] (parse-ymd "in 3 d" {})))
    (is (= [2026 12 15 14] (some-> (parse "dans 2 h" {:locale :fr}) :date ((juxt #(.getFullYear %) #(inc (.getMonth %)) #(.getDate %) #(.getHours %)))))))
  (testing "the holiday parser wins over chrono's shorter matches"
    (is (= "new year's eve" (:text (parse "new year's eve"))))
    (is (= "good friday" (:text (parse "good friday"))))
    (is (= "day after tomorrow" (:text (parse "day after tomorrow"))))))

(deftest invalid-input-test
  (doseq [text [nil "" "   " "asdf" "xyz 123" "1" "12" "n" "ne" "nex" "next" "next f"
                ;; a lone letter is a word still being typed, not a unit
                "next s" "next m" "next w" "this w"
                ;; a month above 12 is not swapped with the day
                "2026-13-01" "on 2026-13-01" "2026-13-01." "2026/13/01"
                (apply str (repeat 25 "tomorrow "))
                (apply str (repeat 201 "x"))]]
    (testing (pr-str text)
      (is (nil? (parse text))))))

(deftest locale-test
  (testing "German UI"
    (check-table
     [["morgen" [2026 12 16]]
      ["übermorgen" [2026 12 17]]
      ["nächsten freitag" [2026 12 25]]
      ["next friday" [2026 12 25]]
      ["christmas" [2026 12 25]]]
     {:locale :de})
    (is (= :de (:locale (parse "übermorgen" {:locale :de}))))
    (is (= :en (:locale (parse "next friday" {:locale :de})))))
  (testing "German bare weekdays move forward, modifiers keep their meaning"
    (check-table
     [["sonntag" [2026 12 20]]
      ["montag" [2026 12 21]]
      ["letzten sonntag" [2026 12 13]]
      ["nächsten montag" [2026 12 21]]]
     {:locale :de}))
  (testing "German \"morgen <time>\" is the morning"
    (doseq [[text hour] [["morgen 9 uhr" 9] ["morgen um 9" 9] ["übermorgen 9 uhr" 9]
                         ["morgen, 9 uhr" 9] ["gestern um 9" 9] ["vorgestern 9 uhr" 9]
                         ["morgen um 21 uhr" 21] ["morgen abend 9 uhr" 21]]]
      (testing text
        (is (= hour (some-> (parse text {:locale :de}) :date .getHours))))))
  (testing "day after tomorrow and other locale phrases"
    (check-table [["après-demain" [2026 12 17]]
                  ["avant-hier" [2026 12 13]]
                  ["lundi" [2026 12 21]]
                  ["lundi dernier" [2026 12 14]]]
                 {:locale :fr})
    (check-table [["pasado mañana" [2026 12 17]]
                  ["lunes" [2026 12 21]]]
                 {:locale :es})
    (check-table [["depois de amanhã" [2026 12 17]]] {:locale :pt-BR})
    (check-table [["dopodomani" [2026 12 17]]
                  ["3/4" [2027 4 3]]]
                 {:locale :it})
    (check-table [["overmorgen" [2026 12 17]]] {:locale :nl})
    (check-table [["明後日" [2026 12 17]]] {:locale :ja})
    (check-table [["周一" [2026 12 21]]] {:locale :zh-CN})
    (check-table [["на этой неделе" [2026 12 14]]] {:locale :ru :week-starts-on 1})
    (check-table [["Minggu depan" [2026 12 22]]] {:locale :id}))
  (testing "Chinese UI"
    (check-table
     [["明天" [2026 12 16]]
      ["后天" [2026 12 17]]
      ["tomorrow" [2026 12 16]]]
     {:locale :zh-CN}))
  (testing "exact translated suggestion labels"
    ;; chrono's de and zh parsers don't read these labels
    (check-table [["下周" [2026 12 22]]] {:locale :zh-CN})
    (check-table [["diese woche" [2026 12 13]]
                  ["DIESE WOCHE" [2026 12 13]]]
                 {:locale :de})
    (is (= {:text "下周" :full? true :locale :zh-CN}
           (select-keys (parse "下周" {:locale :zh-CN}) [:text :full? :locale]))))
  (testing "UI locale without a chrono parser"
    (check-table
     [["next friday" [2026 12 25]]
      ["다음 주" [2026 12 22]]
      ["christmas" [2026 12 25]]]
     {:locale :ko})))

(deftest cjk-week-weekday-test
  ;; Wed 16 Dec 2026. 上周一 / 先週の月曜日 are the Monday of last week, not
  ;; the closest past Monday (this week's). Weeks start on Monday in these
  ;; phrases whatever the user's week start.
  (let [wed (js/Date. 2026 11 16 12 0 0)]
    (doseq [week-starts-on [0 1]]
      (check-table
       [["上周一" [2026 12 7]]
        ["上周三" [2026 12 9]]
        ["上周日" [2026 12 13]]
        ["上个星期一" [2026 12 7]]
        ["上礼拜五" [2026 12 11]]
        ["上上周一" [2026 11 30]]
        ["本周一" [2026 12 14]]
        ["这周日" [2026 12 20]]
        ["下周一" [2026 12 21]]
        ["下个星期三" [2026 12 23]]
        ["下周日" [2026 12 27]]
        ["下下周五" [2027 1 1]]
        ["周一" [2026 12 21]]]
       {:locale :zh-CN :ref-date wed :week-starts-on week-starts-on})
      (check-table
       [["上週一" [2026 12 7]]
        ["上禮拜一" [2026 12 7]]
        ["這週一" [2026 12 14]]
        ["下週日" [2026 12 27]]]
       {:locale :zh-Hant :ref-date wed :week-starts-on week-starts-on})
      (check-table
       [["先週の月曜日" [2026 12 7]]
        ["先週月曜日" [2026 12 7]]
        ["先週の金曜" [2026 12 11]]
        ["先週の日曜日" [2026 12 13]]
        ["先々週の月曜日" [2026 11 30]]
        ["今週の月曜日" [2026 12 14]]
        ["今週の日曜日" [2026 12 20]]
        ["来週の月曜日" [2026 12 21]]
        ["来週の日曜日" [2026 12 27]]
        ["再来週の水曜日" [2026 12 30]]
        ["月曜日" [2026 12 21]]]
       {:locale :ja :ref-date wed :week-starts-on week-starts-on}))
    (testing "on a Monday and a Sunday"
      (check-table [["上周一" [2026 12 7]] ["本周一" [2026 12 14]] ["下周一" [2026 12 21]]]
                   {:locale :zh-CN :ref-date (js/Date. 2026 11 14 12 0 0)})
      (check-table [["上周一" [2026 12 7]] ["本周日" [2026 12 20]] ["下周一" [2026 12 21]]]
                   {:locale :zh-CN :ref-date (js/Date. 2026 11 20 12 0 0)})
      (check-table [["先週の月曜日" [2026 12 7]] ["来週の月曜日" [2026 12 21]]]
                   {:locale :ja :ref-date (js/Date. 2026 11 20 12 0 0)}))
    (testing "the whole phrase is read, in the UI locale"
      (is (= {:text "上周一" :full? true :locale :zh-CN}
             (select-keys (parse "上周一" {:locale :zh-CN :ref-date wed}) [:text :full? :locale])))
      (is (= {:text "先週の月曜日" :full? true :locale :ja}
             (select-keys (parse "先週の月曜日" {:locale :ja :ref-date wed}) [:text :full? :locale]))))))

(deftest translated-labels-beat-locale-parser-test
  ;; A translated suggestion label keeps the English reading of its key:
  ;; chrono's own reading is the closest weekday or a Sunday-start week.
  ;; Only the zh/ja week-relative weekdays above rank before the labels.
  (let [mon (js/Date. 2026 11 14 12 0 0)
        tue (js/Date. 2026 11 15 12 0 0)]
    (doseq [week-starts-on [0 1]]
      (check-table [["Ce vendredi" [2026 12 18]]] {:locale :fr :ref-date mon :week-starts-on week-starts-on})
      (check-table [["Ce lundi" [2026 12 21]]
                    ["Ce vendredi" [2026 12 18]]] {:locale :fr :ref-date tue :week-starts-on week-starts-on})
      (check-table [["Questa domenica" [2026 12 20]]] {:locale :it :ref-date tue :week-starts-on week-starts-on})
      (doseq [locale [:pt-BR :pt-PT]]
        (check-table [["Esta sexta-feira" [2026 12 18]]] {:locale locale :ref-date tue :week-starts-on week-starts-on})))
    (check-table [["Questa settimana" [2026 12 14]]] {:locale :it :ref-date tue :week-starts-on 1})
    (check-table [["Deze week" [2026 12 14]]] {:locale :nl :ref-date tue :week-starts-on 1})
    (check-table [["Deze week" [2026 12 13]]] {:locale :nl :ref-date tue :week-starts-on 0})
    (testing "the label reports the UI locale"
      (is (= :fr (:locale (parse "Ce lundi" {:locale :fr :ref-date tue})))))))

(deftest default-options-test
  (state/set-state! :preferred-language "de")
  (let [result (nlp/parse "morgen")]
    (is (= :de (:locale result)))
    (is (false? (:time? result)))
    (is (instance? js/Date (:date result))))
  (is (some? (nlp/parse "next friday"))))
