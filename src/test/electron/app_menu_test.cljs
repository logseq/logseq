(ns electron.app-menu-test
  (:require [cljs.test :refer [deftest is testing]]
            [electron.app-menu :as app-menu]))

(deftest extra-zoom-accelerator-items-test
  (let [items (app-menu/extra-zoom-accelerator-items)
        by-accel (into {} (map (juxt :accelerator identity) items))]
    (testing "keeps the existing main-row Ctrl/Cmd+= zoom-in shortcut"
      (is (= "zoomin" (:role (get by-accel "CommandOrControl+=")))))
    (testing "registers numpad + for zoom in and numpad - for zoom out"
      (is (= "zoomin" (:role (get by-accel "CommandOrControl+numadd"))))
      (is (= "zoomout" (:role (get by-accel "CommandOrControl+numsub")))))
    (testing "numpad items stay hidden so they do not add extra menus"
      (is (false? (:visible (get by-accel "CommandOrControl+numadd"))))
      (is (false? (:visible (get by-accel "CommandOrControl+numsub")))))))
