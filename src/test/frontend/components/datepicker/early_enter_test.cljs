(ns frontend.components.datepicker.early-enter-test
  (:require [cljs.test :refer [deftest is testing]]
            [frontend.commands :as commands]
            [frontend.components.datepicker.early-enter :as early-enter]
            [frontend.state :as state]))

(defn- fake-el
  "A stand-in DOM element inside `parent`. `popup?` marks a popup wrapper
  (what `closest` finds for the popup selector)."
  [& {:keys [parent popup?]}]
  (let [^js el #js {:isConnected true :parent parent :popup (boolean popup?)}]
    (set! (.-contains el) (fn [^js x]
                            (loop [^js x x]
                              (cond (nil? x) false
                                    (identical? x el) true
                                    :else (recur (.-parent x))))))
    (set! (.-closest el) (fn [selector]
                           (when (= "[data-radix-popper-content-wrapper]" selector)
                             (loop [^js x el]
                               (cond (nil? x) nil
                                     (.-popup x) x
                                     :else (recur (.-parent x)))))))
    el))

(defn- fake-page
  "The editor that runs the command, another block's editor, the popup the
  picker opens in (its frame, the picker root and the picker's input) and an
  unrelated popup."
  []
  (let [popup (fake-el :popup? true)
        frame (fake-el :parent popup)
        root (fake-el :parent frame)
        other-popup (fake-el :popup? true)]
    {:editor (fake-el)
     :other-editor (fake-el)
     :frame frame
     :root root
     :picker-input (fake-el :parent root)
     :other-popup-item (fake-el :parent other-popup)}))

(defn- with-window
  "Runs `f` with a stand-in `window` that records its listeners. `f` gets
  `fire!`, which sends an event of `type` to them and returns whether it was
  stopped, `press!`, a keydown shorthand, and `listening?`."
  [f]
  (let [g js/globalThis
        saved (aget g "window")
        listeners (atom [])
        win #js {:addEventListener (fn [type listener ^js opts]
                                     (swap! listeners conj [type listener (.-capture opts)]))
                 :removeEventListener (fn [type listener ^js opts]
                                        (swap! listeners (fn [ls] (vec (remove #(= % [type listener (.-capture opts)]) ls)))))}
        fire! (fn [type target & [{:keys [key related shift? composing?]}]]
                (let [stopped? (atom false)
                      e #js {:type type
                             :target target
                             :relatedTarget related
                             :key key
                             :isComposing (boolean composing?)
                             :shiftKey (boolean shift?)
                             :ctrlKey false
                             :altKey false
                             :metaKey false
                             :preventDefault (fn [] (reset! stopped? true))
                             :stopPropagation (fn [])}]
                  (doseq [[t listener capture?] @listeners]
                    (when (= type t)
                      (is (true? capture?) "listens before the editor and popups do")
                      (listener e)))
                  @stopped?))
        press! (fn [k target & [opts]] (fire! "keydown" target (assoc opts :key k)))
        listening? #(boolean (seq @listeners))]
    (aset g "window" win)
    (try
      (f {:fire! fire! :press! press! :listening? listening?})
      (finally
        (early-enter/release!)
        (if (undefined? saved) (js-delete g "window") (aset g "window" saved))))))

(deftest enter-while-the-picker-opens-test
  (with-window
    (fn [{:keys [press! listening?]}]
      (let [{:keys [editor root picker-input]} (fake-page)
            commits (atom 0)]
        (early-enter/hold! editor)
        (is (listening?))
        (testing "Enter in the editor before the picker opens is stopped and remembered"
          (is (true? (press! "Enter" editor)))
          (is (true? (press! "Enter" editor)) "a second one is not counted twice"))
        (testing "the picker commits it once when it opens"
          (early-enter/take! root #(swap! commits inc))
          (is (= 1 @commits))
          (is (not (listening?))))
        (testing "later Enters are the picker's own"
          (is (false? (press! "Enter" picker-input)))
          (is (= 1 @commits)))))))

(deftest enter-before-the-picker-focuses-test
  (with-window
    (fn [{:keys [fire! press! listening?]}]
      (let [{:keys [editor frame root]} (fake-page)
            commits (atom 0)]
        (early-enter/hold! editor)
        (early-enter/take! root #(swap! commits inc))
        (is (zero? @commits) "nothing to commit yet")
        (testing "the popup taking focus keeps the hold"
          (fire! "focusout" editor {:related frame})
          (fire! "focusin" frame {:related editor})
          (is (listening?)))
        (testing "Enter before the picker's input has focus commits"
          (is (true? (press! "Enter" frame)))
          (is (= 1 @commits))
          (is (not (listening?))))))))

(deftest focus-in-the-picker-ends-the-hold-test
  (with-window
    (fn [{:keys [press! listening?]}]
      (let [{:keys [editor root picker-input]} (fake-page)
            commits (atom 0)]
        (early-enter/hold! editor)
        (early-enter/take! root #(swap! commits inc))
        (early-enter/release!)
        (is (not (listening?)))
        (is (false? (press! "Enter" picker-input)))
        (is (zero? @commits))))))

(deftest other-keys-end-the-hold-test
  (with-window
    (fn [{:keys [press! listening?]}]
      (let [{:keys [editor root]} (fake-page)]
        (testing "a lone modifier keeps holding"
          (early-enter/hold! editor)
          (is (false? (press! "Shift" editor)))
          (is (listening?)))
        (testing "Shift+Enter is not held"
          (is (false? (press! "Enter" editor {:shift? true})))
          (is (not (listening?))))
        (testing "Escape is not held"
          (early-enter/hold! editor)
          (is (false? (press! "Escape" editor)))
          (is (not (listening?))))
        (testing "Enter that confirms an IME composition is not held"
          (early-enter/hold! editor)
          (is (false? (press! "Enter" editor {:composing? true})))
          (is (not (listening?))))
        (testing "a picker opening after the hold ended commits nothing"
          (let [commits (atom 0)]
            (early-enter/take! root #(swap! commits inc))
            (is (zero? @commits))))))))

(deftest leaving-the-editor-ends-the-hold-test
  (with-window
    (fn [{:keys [fire! press! listening?]}]
      (let [{:keys [^js editor other-editor frame root]} (fake-page)
            commits (atom 0)
            open-picker! #(early-enter/take! root (fn [] (swap! commits inc)))]
        (testing "clicks and focus in the editor or the opening popup keep holding"
          (early-enter/hold! editor)
          (fire! "pointerdown" editor)
          (fire! "focusin" frame)
          (fire! "pointerdown" frame)
          (fire! "focusout" editor {:related frame})
          (is (listening?)))
        (testing "a click in another block ends the hold; Enter there is its own"
          (early-enter/hold! editor)
          (fire! "pointerdown" other-editor)
          (is (not (listening?)))
          (is (false? (press! "Enter" other-editor)))
          (open-picker!)
          (is (zero? @commits)))
        (testing "a held Enter is dropped when the user leaves before the picker opens"
          (early-enter/hold! editor)
          (is (true? (press! "Enter" editor)))
          (fire! "pointerdown" other-editor)
          (fire! "focusin" other-editor)
          (is (false? (press! "Enter" other-editor)))
          (open-picker!)
          (is (zero? @commits)))
        (testing "focus moving to another editor ends the hold"
          (early-enter/hold! editor)
          (fire! "focusin" other-editor)
          (is (not (listening?))))
        (testing "the editor losing focus to nothing (it closed) ends the hold"
          (early-enter/hold! editor)
          (fire! "focusout" editor {:related nil})
          (is (not (listening?))))
        (testing "Enter outside the editor and the popup is not held"
          (early-enter/hold! editor)
          (is (false? (press! "Enter" other-editor)))
          (is (not (listening?)))
          (open-picker!)
          (is (zero? @commits)))
        (testing "a picker opening after its editor went away commits nothing"
          (early-enter/hold! editor)
          (is (true? (press! "Enter" editor)))
          (set! (.-isConnected editor) false)
          (open-picker!)
          (is (zero? @commits))
          (is (not (listening?))))))))

(deftest only-the-pickers-popup-counts-once-open-test
  (with-window
    (fn [{:keys [press! listening?]}]
      (let [{:keys [editor root other-popup-item]} (fake-page)
            commits (atom 0)]
        (early-enter/hold! editor)
        (early-enter/take! root #(swap! commits inc))
        (is (false? (press! "Enter" other-popup-item)))
        (is (not (listening?)))
        (is (zero? @commits))))))

(deftest unmount-ends-only-its-own-hold-test
  (with-window
    (fn [{:keys [press! listening?]}]
      (let [{:keys [editor root]} (fake-page)
            commits (atom 0)]
        (early-enter/hold! editor)
        (let [unmount! (early-enter/take! root #(swap! commits inc))]
          (testing "another command's hold outlives the old picker"
            (early-enter/hold! editor)
            (unmount!)
            (is (listening?))
            (is (true? (press! "Enter" editor)))
            (is (zero? @commits) "the old picker doesn't commit")))
        (let [unmount! (early-enter/take! root #(swap! commits inc))]
          (is (= 1 @commits) "the new picker does")
          (early-enter/hold! editor)
          (early-enter/take! root (fn []))
          (unmount!)
          (is (listening?) "an unmount after the take doesn't end a newer hold"))))))

(deftest date-commands-hold-enter-test
  (with-window
    (fn [{:keys [press! listening?]}]
      (let [{:keys [editor root]} (fake-page)
            *input (atom editor)]
        (with-redefs [state/get-input (fn [] @*input)
                      state/pub-event! (fn [_])
                      state/set-editor-action! (fn [_])
                      state/set-timestamp-block! (fn [_])]
          (doseq [[command step] {"/Date picker" [:editor/show-date-picker]
                                  "/Scheduled" [:editor/set-scheduled]
                                  "/Deadline" [:editor/set-deadline]}]
            (testing (str command " holds an Enter pressed in its editor before its picker opens")
              (let [commits (atom 0)]
                (commands/handle-step step)
                (is (true? (press! "Enter" editor)))
                (early-enter/take! root #(swap! commits inc))
                (is (= 1 @commits))
                (is (not (listening?))))))
          (testing "without an editor nothing is held"
            (reset! *input nil)
            (commands/handle-step [:editor/set-scheduled])
            (is (not (listening?)))))))))
