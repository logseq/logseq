(ns logseq.tasks.util-test
  (:require [logseq.tasks.unicode :refer [samples]]
            [cljs.test :refer [deftest is]]
            [logseq.tasks.util :as util]))

(deftest display-width-handles-wide-and-combining-characters
  (doseq [[text columns] [[(:rare_grin_nfd samples) 5] [(:shalom samples) 4] [(:cn_flag samples) 2]]]
    (is (= columns (util/display-width text)) text))
  (is (= 5 (util/display-width "hello")))
  (is (= 4 (util/display-width (:chinese samples))))
  (is (= 4 (util/display-width "한국")))
  (is (= 1 (util/display-width (:e_nfd samples)))))

(deftest render-table-right-aligns-columns-using-display-width
  (is (.includes (util/render-table [{:text (:emoji_heart samples)}]) (:emoji_heart samples)))
  (is (= (str "| :text |\n|-------|\n|   " (:rare_nfd samples) " |\n|  " (:shalom samples) " |\n")
         (util/render-table [{:text (:rare_nfd samples)} {:text (:shalom samples)}])))
  (is (= (str "| :locale | :language |\n"
              "|---------+-----------|\n"
              "|     :en |   English |\n"
              "|     :ja |    日本語 |\n"
              "|     :ko |      한국 |\n")
         (util/render-table [{:locale :en :language "English"}
                             {:locale :ja :language "日本語"}
                             {:locale :ko :language "한국"}]))))
