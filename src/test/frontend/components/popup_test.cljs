(ns frontend.components.popup-test
  (:require [cljs.test :refer [deftest is testing]]
            [logseq.shui.popup.core :as shui-popup]
            [logseq.shui.popup.scrollbar :as scrollbar]))

(deftest popup-without-anchor-event-test
  (let [id :popup-without-anchor]
    (is (= id (shui-popup/show! nil (fn [] [:div "Downloading"]) {:id id})))
    (is (some? (shui-popup/get-popup id)))
    (shui-popup/hide! id)))

(defn- fake-el
  "A stand-in for a DOM element: `closest` answers from `closest-map`, a map of
  selector to element."
  [closest-map & {:keys [attrs]}]
  #js {:closest (fn [selector] (get closest-map selector))
       :getAttribute (fn [k] (get attrs k))
       :removeAttribute (fn [_k])})

(deftest popup-boundary-test
  (let [popup-boundary #'shui-popup/popup-boundary
        dialog-body (fake-el {})]
    (testing "no boundary outside a marked container"
      (is (nil? (popup-boundary nil)))
      (is (nil? (popup-boundary (fake-el {})))))
    (testing "the nearest marked container bounds the popup"
      (is (identical? dialog-body
                      (popup-boundary (fake-el {"[data-popup-boundary]" dialog-body})))))
    (testing "a popup opened from inside another popup inherits its boundary"
      (let [id :popup-boundary-owner
            owner-target (fake-el {"[data-popup-boundary]" dialog-body})
            popup-content (fake-el {} :attrs {"data-popup-id" (str id)})
            nested-target (fake-el {"[data-popup-id]" popup-content})]
        (shui-popup/show! [10 10] (fn [] [:div "Choose"]) {:id id :target owner-target})
        (is (identical? dialog-body (popup-boundary nested-target)))
        (shui-popup/hide! id)
        (is (nil? (popup-boundary nested-target))
            "no boundary once the owner popup is gone")))))

(deftest escape-handled-test
  (let [e #js {:defaultPrevented false}]
    (is (false? (shui-popup/escape-handled? e)))
    (testing "an Escape a popup closed on is handled"
      (.add @#'shui-popup/*escape-events e)
      (is (true? (shui-popup/escape-handled? e))))))

(deftest overlay-scrollbar-thumb-geometry-test
  (let [thumb-geometry #'scrollbar/thumb-geometry
        scroller (fn [scroll-top]
                   #js {:clientHeight 204 :scrollHeight 816 :scrollTop scroll-top})]
    (testing "thumb length follows the visible share of the content, inset 2px at each end"
      (let [{:keys [track size offset]} (thumb-geometry (scroller 0) :y)]
        (is (= 200 track))
        (is (= 50 size))
        (is (= 0 offset))))
    (testing "thumb reaches the end of the track at the end of the content"
      (is (= 150 (:offset (thumb-geometry (scroller 612) :y)))))
    (testing "thumb never gets shorter than the minimum"
      (is (= 24 (:size (thumb-geometry #js {:clientHeight 204 :scrollHeight 100000 :scrollTop 0} :y)))))
    (testing "horizontal axis reads the width and scrollLeft"
      (is (= {:track 96 :size 48 :offset 48}
             (thumb-geometry #js {:clientWidth 100 :scrollWidth 200 :scrollLeft 100} :x))))))
