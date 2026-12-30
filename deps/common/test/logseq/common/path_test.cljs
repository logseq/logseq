(ns logseq.common.path-test
  (:require [logseq.test-text :refer [sample]]
            [cljs.test :refer [deftest is testing]]
            [logseq.common.path :as path]))

(deftest filename
  (is (= nil (path/filename "/path/to/dir/")))
  (is (= (sample "file-name") (path/filename (str "/path/to/dir/" (sample "file-name")))))
  (is (= (sample "file-name") (path/filename (str "dir/" (sample "file-name"))))))

(deftest split-ext
  (is (= [(sample "some-song") "mp3"] (path/split-ext (sample "some-song.MP3"))))
  (is (= [(sample "some-song") ""] (path/split-ext (sample "some-song"))))
  (is (= [(sample "some-file.edn") "txt"] (path/split-ext (sample "some-file.edn.txt")))))

(deftest path-join
  (testing "path-join"
    (is (= "foo/bar" (path/path-join "foo" "bar")))
    (is (= "foo/bar" (path/path-join "foo/" "bar")))
    (is (= "foo/bar" (path/path-join nil "foo" "bar"))
        "global dir")
    (is (= "/foo/bar/baz/asdf" (path/path-join "/foo/bar//baz/asdf/quux/..")))
    (is (= "assets:///foo.bar/baz" (path/path-join "assets:///foo.bar" "baz")))
    (is (= "assets:///foo.bar/baz" (path/path-join "assets:///foo.bar/" "baz")))
    (is (= (str "file:///D:/" (js/encodeURIComponent (sample "a.txt"))) (path/path-join "file://" (str "D:/" (sample "a.txt")))))
    (is (= "file:///c:/x" (path/path-join "file://" "c:/x")))
    (is (= (str "//NAS/" (sample "MyGraph/logseq/config.edn")) (path/path-join (str "//NAS/" (sample "MyGraph")) "logseq/config.edn")))))

(deftest prepend-protocol
  (testing "prepend-protocol"
    (is (= "file:///home/logseq/graph" (path/prepend-protocol "file:" "/home/logseq/graph")))
    (is (= "file:///C:/Graph/pages" (path/prepend-protocol "file:" "C:/Graph/pages")))
    (is (= (str "file://NAS/" (sample "MyGraph")) (path/prepend-protocol "file:" (str "//NAS/" (sample "MyGraph"))))
        "Windows UNC URL")))

(deftest file-url-or-path->path
  (testing "file URL paths"
    (is (= (str "D:/" (sample "a.txt")) (path/file-url-or-path->path (str "file:///D:/" (sample "a.txt")))))
    (is (= "c:/x" (path/file-url-or-path->path "file:///c:/x")))
    (is (= "//nas/share/x" (path/file-url-or-path->path "file://NAS/share/x")))
    (is (= (str "D:/" (sample "a.txt")) (path/file-url-or-path->path (str "file:///D%3A/" (sample "a.txt")))))
    (is (= (str "/home/admin/" (sample "a.txt")) (path/file-url-or-path->path (str "file:///home/admin/" (sample "a.txt")))))
    ;; Electron assets:// URLs protect a Windows drive colon as /logseq__colon/
    (is (= (str "C:/graph/assets/" (sample "a.txt")) (path/file-url-or-path->path (str "assets:///C/logseq__colon/graph/assets/" (sample "a.txt")))))
    (is (= (str "/D:/" (sample "a.txt")) (path/file-url-or-path->path (str "/D:/" (sample "a.txt")))))
    (is (= "/D:\\a.txt" (path/file-url-or-path->path "/D:\\a.txt")))
    (is (= (str "/home/admin/" (sample "a.txt")) (path/file-url-or-path->path (str "/home/admin/" (sample "a.txt")))))))

(deftest path-absolute
  (testing "absolute"
    (is (true? (path/absolute? "D:\\sources\\sources.md")))
    (is (true? (path/absolute? (str "/home/" (sample "xxx/logseq/test.md")))))
    (is (false? (path/absolute? (str "logseq/" (sample "test.md")))))
    (is (false? (path/absolute? (sample "test.md"))))
    (is (false? (path/absolute? "test")))
    (is (false? (path/absolute? (str "D:" (sample "test.md")))))))

(deftest protocol-url
  (testing "protocol url"
    (is (true? (path/protocol-url? "mailto:help@logseq.com")))
    (is (true? (path/protocol-url? "https://logseq.com")))
    (is (true? (path/protocol-url? "ftp://logseq.com")))
    (is (true? (path/protocol-url? (str "file:///home/" (sample "xxx/logseq/test.md")))))
    (is (true? (path/protocol-url? (str "assets:///home/" (sample "xxx/logseq/test.md")))))
    (is (false? (path/protocol-url? (str "logseq/" (sample "test.md")))))
    (is (false? (path/protocol-url? (sample "test.md"))))
    (is (false? (path/protocol-url? "test")))
    (is (false? (path/protocol-url? (str "D:" (sample "test.md")))))))

(deftest invalid-or-bare-protocol-urls
  (testing "invalid or bare protocol URLs do not crash"
    (is (string? (path/url-to-path "assets://")))
    (is (string? (path/url-to-path "file://")))
    (is (= "assets:///foo" (path/path-join "assets://" "foo")))
    (is (string? (path/path-join "file://" "assets://")))
    (is (string? (path/url-normalize "assets://")))))
