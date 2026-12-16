(ns frontend.components.datepicker.early-enter-test
  (:require [cljs.test :refer [deftest is testing]]
            [frontend.commands :as commands]
            [frontend.components.datepicker.early-enter :as early-enter]
            [frontend.state :as state]))

(defn- with-window
  "Runs `f` with a stand-in `window` that records its keydown listeners. `f`
  gets `press!`, which sends a keydown to them and returns whether it was
  stopped, and `listening?`."
  [f]
  (let [g js/globalThis
        saved (aget g "window")
        listeners (atom [])
        win #js {:addEventListener (fn [type listener ^js opts]
                                     (swap! listeners conj [type listener (.-capture opts)]))
                 :removeEventListener (fn [type listener ^js opts]
                                        (swap! listeners (fn [ls] (vec (remove #(= % [type listener (.-capture opts)]) ls)))))}
        press! (fn [k & [{:keys [shift? composing?]}]]
                 (let [stopped? (atom false)
                       e #js {:key k
                              :isComposing (boolean composing?)
                              :shiftKey (boolean shift?)
                              :ctrlKey false
                              :altKey false
                              :metaKey false
                              :preventDefault (fn [] (reset! stopped? true))
                              :stopPropagation (fn [])}]
                   (doseq [[type listener capture?] @listeners]
                     (when (= "keydown" type)
                       (is (true? capture?) "listens before the editor and popups do")
                       (listener e)))
                   @stopped?))
        listening? #(boolean (seq @listeners))]
    (aset g "window" win)
    (try
      (f {:press! press! :listening? listening?})
      (finally
        (early-enter/release!)
        (if (undefined? saved) (js-delete g "window") (aset g "window" saved))))))

(deftest enter-while-the-picker-opens-test
  (with-window
    (fn [{:keys [press! listening?]}]
      (let [commits (atom 0)]
        (early-enter/hold!)
        (is (listening?))
        (testing "Enter before the picker opens is stopped and remembered"
          (is (true? (press! "Enter")))
          (is (true? (press! "Enter")) "a second one is not counted twice"))
        (testing "the picker commits it once when it opens"
          (early-enter/take! #(swap! commits inc))
          (is (= 1 @commits))
          (is (not (listening?))))
        (testing "later Enters are the picker's own"
          (is (false? (press! "Enter")))
          (is (= 1 @commits)))))))

(deftest enter-before-the-picker-focuses-test
  (with-window
    (fn [{:keys [press! listening?]}]
      (let [commits (atom 0)]
        (early-enter/hold!)
        (early-enter/take! #(swap! commits inc))
        (is (zero? @commits) "nothing to commit yet")
        (is (listening?))
        (testing "Enter before the picker's input has focus commits"
          (is (true? (press! "Enter")))
          (is (= 1 @commits))
          (is (not (listening?))))))))

(deftest focus-in-the-picker-ends-the-hold-test
  (with-window
    (fn [{:keys [press! listening?]}]
      (let [commits (atom 0)]
        (early-enter/hold!)
        (early-enter/take! #(swap! commits inc))
        (early-enter/release!)
        (is (not (listening?)))
        (is (false? (press! "Enter")))
        (is (zero? @commits))))))

(deftest other-keys-end-the-hold-test
  (with-window
    (fn [{:keys [press! listening?]}]
      (testing "a lone modifier keeps holding"
        (early-enter/hold!)
        (is (false? (press! "Shift")))
        (is (listening?)))
      (testing "Shift+Enter is not held"
        (is (false? (press! "Enter" {:shift? true})))
        (is (not (listening?))))
      (testing "Escape is not held"
        (early-enter/hold!)
        (is (false? (press! "Escape")))
        (is (not (listening?))))
      (testing "Enter that confirms an IME composition is not held"
        (early-enter/hold!)
        (is (false? (press! "Enter" {:composing? true})))
        (is (not (listening?))))
      (testing "a picker opening after the hold ended commits nothing"
        (let [commits (atom 0)]
          (early-enter/take! #(swap! commits inc))
          (is (zero? @commits)))))))

(deftest unmount-ends-only-its-own-hold-test
  (with-window
    (fn [{:keys [press! listening?]}]
      (let [commits (atom 0)]
        (early-enter/hold!)
        (let [unmount! (early-enter/take! #(swap! commits inc))]
          (testing "another command's hold outlives the old picker"
            (early-enter/hold!)
            (unmount!)
            (is (listening?))
            (is (true? (press! "Enter")))
            (is (zero? @commits) "the old picker doesn't commit")))
        (let [unmount! (early-enter/take! #(swap! commits inc))]
          (is (= 1 @commits) "the new picker does")
          (early-enter/hold!)
          (early-enter/take! (fn []))
          (unmount!)
          (is (listening?) "an unmount after the take doesn't end a newer hold"))))))

(deftest date-commands-hold-enter-test
  (with-window
    (fn [{:keys [press! listening?]}]
      (with-redefs [state/pub-event! (fn [_])
                    state/set-editor-action! (fn [_])
                    state/set-timestamp-block! (fn [_])]
        (doseq [[command step] {"/Date picker" [:editor/show-date-picker]
                                "/Scheduled" [:editor/set-scheduled]
                                "/Deadline" [:editor/set-deadline]}]
          (testing (str command " holds an Enter pressed before its picker opens")
            (let [commits (atom 0)]
              (commands/handle-step step)
              (is (true? (press! "Enter")))
              (early-enter/take! #(swap! commits inc))
              (is (= 1 @commits))
              (is (not (listening?))))))))))
