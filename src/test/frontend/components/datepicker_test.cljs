(ns frontend.components.datepicker-test
  (:require ["react" :as react]
            ["react-dom/server" :as react-dom-server]
            [cljs.test :refer [deftest is testing]]
            [frontend.commands :as commands]
            [frontend.components.datepicker :as datepicker]
            [frontend.date :as date]
            [frontend.handler.editor :as editor-handler]
            [frontend.state :as state]))

(defn- ymd
  [^js d]
  [(.getFullYear d) (inc (.getMonth d)) (.getDate d)])

(deftest editor-date-picker-inserts-journal-ref-test
  (let [selected-date (js/Date. 2026 4 20)
        app-state* (atom {:date-picker/date selected-date})
        combobox-opts* (atom nil)
        inserted* (atom [])]
    (with-redefs [state/state app-state*
                  state/set-state! (fn [k v & _] (swap! app-state* assoc k v) nil)
                  state/clear-editor-action! (fn [] nil)
                  date/js-date->journal-title (fn [d] (str "journal " (.getFullYear d) "-" (inc (.getMonth d)) "-" (.getDate d)))
                  editor-handler/insert-command! (fn [& args]
                                                   (swap! inserted* conj args))
                  datepicker/date-combobox (fn [opts]
                                             (reset! combobox-opts* opts)
                                             (.createElement react "div"))]
      (.renderToStaticMarkup react-dom-server (datepicker/date-picker "edit-block" nil))
      (testing "the remembered date is shown as selected"
        (is (= selected-date (:selected @combobox-opts*))))
      (testing "a pick inserts a journal page reference once"
        (reset! commands/*current-command :date-picker)
        ((:on-select @combobox-opts*) (js/Date. 2026 11 25))
        (is (= [["edit-block" "[[journal 2026-12-25]]" nil {:command :page-ref}]]
               @inserted*))
        (is (nil? @commands/*current-command))
        (is (= [2026 12 25] (ymd (:date-picker/date @app-state*))))))))

(deftest grid-nav-target-test
  (let [nav #'datepicker/grid-nav-target
        tue (js/Date. 2026 11 15)]
    (testing "arrow keys mirror the grid's day/week moves"
      (is (= [2026 12 14] (ymd (nav tue "ArrowLeft" false 0))))
      (is (= [2026 12 16] (ymd (nav tue "ArrowRight" false 0))))
      (is (= [2026 12 8] (ymd (nav tue "ArrowUp" false 0))))
      (is (= [2026 12 22] (ymd (nav tue "ArrowDown" false 0)))))
    (testing "page keys move by month, shift by year"
      (is (= [2026 11 15] (ymd (nav tue "PageUp" false 0))))
      (is (= [2027 1 15] (ymd (nav tue "PageDown" false 0))))
      (is (= [2025 12 15] (ymd (nav tue "PageUp" true 0))))
      (is (= [2027 12 15] (ymd (nav tue "PageDown" true 0)))))
    (testing "home/end respect the configured week start"
      (is (= [2026 12 13] (ymd (nav tue "Home" false 0))) "Sunday start")
      (is (= [2026 12 19] (ymd (nav tue "End" false 0))) "Sunday start")
      (is (= [2026 12 14] (ymd (nav tue "Home" false 1))) "Monday start")
      (is (= [2026 12 20] (ymd (nav tue "End" false 1))) "Monday start"))
    (testing "other keys are not grid keys"
      (is (nil? (nav tue "a" false 0)))
      (is (nil? (nav tue "Enter" false 0))))))

(deftest month-math-test
  (let [add-months #'datepicker/add-months
        add-days #'datepicker/add-days]
    (testing "moving months keeps the day when it exists"
      (is (= [2027 2 28] (ymd (add-months (js/Date. 2027 0 31) 1))))
      (is (= [2028 2 29] (ymd (add-months (js/Date. 2028 0 31) 1))))
      (is (= [2026 11 30] (ymd (add-months (js/Date. 2026 11 31) -1)))))
    (testing "navigation is clamped to years 1000-3000"
      (is (= [3000 12 31] (ymd (add-days (js/Date. 3000 11 31) 1))))
      (is (= [1000 1 1] (ymd (add-months (js/Date. 1000 0 15) -1)))))))
