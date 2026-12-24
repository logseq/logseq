(ns electron.window-show-test
  (:require [cljs.test :refer [async deftest is testing]]
            [electron.window-show :as window-show]))

(defn- fake-window
  "A BrowserWindow stand-in: records `.once` handlers on the window and on its
  webContents, and counts `.show` calls."
  []
  (let [handlers (atom {})
        shows (atom 0)
        once (fn [target] (fn [event f] (swap! handlers assoc [target event] f)))]
    {:win #js {:once (once :win)
               :show #(swap! shows inc)
               :isDestroyed (constantly false)
               :webContents #js {:once (once :web-contents)}}
     :fire! (fn [target event] ((get @handlers [target event])))
     :shows shows}))

(deftest shows-on-did-finish-load-when-ready-to-show-never-fires-test
  (let [{:keys [win fire! shows]} (fake-window)
        on-show (atom 0)]
    (window-show/show-once! win #(swap! on-show inc) 60000)
    (is (= 0 @shows))
    (fire! :web-contents "did-finish-load")
    (is (= 1 @shows))
    (is (= 1 @on-show))))

(deftest shows-once-when-both-events-fire-test
  (let [{:keys [win fire! shows]} (fake-window)
        on-show (atom 0)]
    (window-show/show-once! win #(swap! on-show inc) 60000)
    (fire! :win "ready-to-show")
    (fire! :web-contents "did-finish-load")
    (is (= 1 @shows))
    (is (= 1 @on-show))))

(deftest shows-after-the-fallback-when-no-event-fires-test
  (testing "a window whose page never loads or paints is still shown"
    (async done
      (let [{:keys [win fire! shows]} (fake-window)]
        (window-show/show-once! win (fn []) 10)
        (js/setTimeout (fn []
                         (is (= 1 @shows))
                         (fire! :win "ready-to-show")
                         (is (= 1 @shows))
                         (done))
                       50)))))
