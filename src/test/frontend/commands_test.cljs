(ns frontend.commands-test
  (:require [cljs.test :refer [deftest is testing]]
            [frontend.commands :as commands]
            [frontend.state :as state]))

(def ^:private time-and-date-commands
  [["Tomorrow" [] "" :icon/tomorrow "TIME & DATE"]
   ["Yesterday" [] "" :icon/yesterday "TIME & DATE"]
   ["Today" [] "" :icon/today "TIME & DATE"]
   ["Current time" [] "" :icon/clock "TIME & DATE"]
   ["Date picker" [] "" :icon/calendar "TIME & DATE"]
   ["Query" [] "" :icon/query "ADVANCED"]])

(defn- matched-titles
  [query commands]
  (mapv first (commands/get-matched-commands query commands)))

(deftest get-matched-commands-matches-command-groups
  (testing "English users can filter slash commands by visible group name"
    (with-redefs [state/get-state (constantly {:preferred-language :en})]
      (let [matched (commands/get-matched-commands
                     "status"
                     [["Todo" [[:editor/set-block-marker "TODO"]] "" :icon/circle "Task status"]
                      ["Done" [[:editor/set-block-marker "DONE"]] "" :icon/check "Task status"]
                      ["Query" [[:editor/insert-query]] "" :icon/search "Advanced"]])]
        (is (= #{"Todo" "Done"}
               (set (map first matched)))))))

  (testing "localized users can filter slash commands by English group name"
    (with-redefs [state/get-state (constantly {:preferred-language :fr})]
      (let [matched (commands/get-matched-commands
                     "task status"
                     [(with-meta ["A faire" [[:editor/set-block-marker "TODO"]] "" :icon/circle "Statut de tache"]
                        {:en-text "Todo"
                         :en-group-name "Task status"})
                      (with-meta ["Requete" [[:editor/insert-query]] "" :icon/search "Avancé"]
                        {:en-text "Query"
                         :en-group-name "Advanced"})])]
        (is (= ["A faire"]
               (map first matched)))))))

(deftest get-matched-commands-prefers-title-over-group
  (testing "/time selects Current time instead of the TIME & DATE group"
    (with-redefs [state/get-state (constantly {:preferred-language :en})]
      (let [titles (matched-titles "time" time-and-date-commands)]
        (is (= "Current time" (first titles)))
        (is (= #{"Current time" "Tomorrow" "Yesterday" "Today" "Date picker"}
               (set titles))))))

  (testing "/date still prefers Date picker while keeping TIME & DATE results"
    (with-redefs [state/get-state (constantly {:preferred-language :en})]
      (let [titles (matched-titles "date" time-and-date-commands)]
        (is (= "Date picker" (first titles)))
        (is (= #{"Date picker" "Tomorrow" "Yesterday" "Today" "Current time"}
               (set titles))))))

  (testing "/day prefers Today and Yesterday over other TIME & DATE commands"
    (with-redefs [state/get-state (constantly {:preferred-language :en})]
      (let [titles (matched-titles "day" time-and-date-commands)]
        (is (= "Today" (first titles)))
        (is (= ["Today" "Yesterday"] titles)))))

  (testing "non-English title match still outranks a group-name starts-with"
    (with-redefs [state/get-state (constantly {:preferred-language :de})]
      (let [commands [(with-meta ["Morgen" [] "" :icon/tomorrow "ZEIT & DATUM"]
                        {:en-text "Tomorrow"
                         :en-group-name "TIME & DATE"})
                      (with-meta ["Aktuelle Zeit" [] "" :icon/clock "ZEIT & DATUM"]
                        {:en-text "Current time"
                         :en-group-name "TIME & DATE"})]
            titles (matched-titles "zeit" commands)]
        (is (= "Aktuelle Zeit" (first titles)))
        (is (= #{"Aktuelle Zeit" "Morgen"} (set titles))))))

  (testing "English query in another locale prefers the Current time title"
    (with-redefs [state/get-state (constantly {:preferred-language :fr})]
      (let [commands [(with-meta ["Demain" [] "" :icon/tomorrow "HEURE ET DATE"]
                        {:en-text "Tomorrow"
                         :en-group-name "TIME & DATE"})
                      (with-meta ["Heure actuelle" [] "" :icon/clock "HEURE ET DATE"]
                        {:en-text "Current time"
                         :en-group-name "TIME & DATE"})]
            titles (matched-titles "time" commands)]
        (is (= "Heure actuelle" (first titles))))))

  (testing "zh-CN group labels that start with the query do not hide the title match"
    (with-redefs [state/get-state (constantly {:preferred-language :zh-CN})]
      (let [commands [(with-meta ["明天" [] "" :icon/tomorrow "时间与日期"]
                        {:en-text "Tomorrow"
                         :en-group-name "TIME & DATE"
                         :pinyin-text "mt"
                         :pinyin-group-name "sjyrq"})
                      (with-meta ["当前时间" [] "" :icon/clock "时间与日期"]
                        {:en-text "Current time"
                         :en-group-name "TIME & DATE"
                         :pinyin-text "dqsj"
                         :pinyin-group-name "sjyrq"})]
            titles (matched-titles "时间" commands)]
        (is (= "当前时间" (first titles)))
        (is (= #{"当前时间" "明天"} (set titles))))))

  (testing "Italian /time prefers Current time over YouTube timestamp"
    (with-redefs [state/get-state (constantly {:preferred-language :it})]
      (let [commands [(with-meta ["Domani" [] "" :icon/tomorrow "ORA E DATA"]
                        {:en-text "Tomorrow"
                         :en-group-name "TIME & DATE"})
                      (with-meta ["Ora attuale" [] "" :icon/clock "ORA E DATA"]
                        {:en-text "Current time"
                         :en-group-name "TIME & DATE"})
                      (with-meta ["Incorpora timestamp YouTube" [] "" :icon/videoEmbed "AVANZATE"]
                        {:en-text "Embed YouTube timestamp"
                         :en-group-name "ADVANCED"})]
            titles (matched-titles "time" commands)]
        (is (= "Ora attuale" (first titles))))))

  (testing "Portuguese /time prefers Current time over YouTube timestamp"
    (doseq [lang [:pt-BR :pt-PT]]
      (with-redefs [state/get-state (constantly {:preferred-language lang})]
        (let [commands [(with-meta ["Amanhã" [] "" :icon/tomorrow "HORA E DATA"]
                          {:en-text "Tomorrow"
                           :en-group-name "TIME & DATE"})
                        (with-meta ["Hora atual" [] "" :icon/clock "HORA E DATA"]
                          {:en-text "Current time"
                           :en-group-name "TIME & DATE"})
                        (with-meta ["Incorporar timestamp do YouTube" [] "" :icon/videoEmbed "AVANÇADO"]
                          {:en-text "Embed YouTube timestamp"
                           :en-group-name "ADVANCED"})]
              titles (matched-titles "time" commands)]
          (is (= "Hora atual" (first titles))
              (str lang)))))))
