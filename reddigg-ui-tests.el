;;; reddigg-ui-tests.el --- Tests for reddigg-ui.el -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Ivan

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;;; Commentary:

;; Offline tests for the parts of reddigg-ui that are worth pinning
;; down without a server, a reddit tab or a frame: how a post's image
;; URLs are picked, which larger file sits behind a preview, what the
;; viewer's list of images is and where it starts, which picture I
;; means at point, the gallery counter, the size caps, the clickable
;; header hints, and the one-download-per-URL rule.  Nothing here
;; reaches the network.
;;
;; `reddigg-ui' is loaded on demand rather than at the top of the file:
;; this file must byte-compile in an Emacs that has no package
;; directories (the lint that checks it does), and `reddigg-ui' pulls
;; `promise', `ht' and friends.
;;
;;   emacs -Q --batch -L . -l reddigg-ui-tests.el -f ert-run-tests-batch-and-exit
;;   emacs -Q --batch -L ~/dev/reddigg -l reddigg-ui-tests.el -f ert-run-tests-batch-and-exit
;;
;; With `-L .' and the packages installed, `package-initialize' has to
;; have run; in his config it has.

;;; Code:

(require 'ert)

(defvar reddigg-ui-thumb-dir)
(defvar reddigg-ui-image-width)
(defvar reddigg-ui--inflight)
(defvar reddigg-ui--waiters)
(defvar reddigg-ui--posts)
(defvar reddigg-ui--gal-urls)
(defvar reddigg-ui--gal-index)
(defvar reddigg-ui--post)
(defvar reddigg-ui--img-entries)
(defvar reddigg-ui--img-index)
(defvar reddigg-ui--img-want)
(defvar reddigg-ui--entry-config)
(defvar reddigg-ui--user)
(defvar reddigg-ui--tab)
(defvar reddigg-ui--sub)
(defvar reddigg-ui--sort)
(defvar reddigg-ui--scope)
(defvar reddigg-ui--after)
(defvar reddigg-ui-limit)
(defvar reddigg-ui-motion-keys)

(declare-function reddigg-ui--age "reddigg-ui" (epoch))
(declare-function reddigg-ui--animate "reddigg-ui" (img pos))
(declare-function reddigg-ui--ensure-file "reddigg-ui" (url then))
(declare-function reddigg-ui--format-body "reddigg-ui" (text))
(declare-function reddigg-ui--gallery-label "reddigg-ui" ())
(declare-function reddigg-ui--gallery-urls "reddigg-ui" (post))
(declare-function reddigg-ui--hints "reddigg-ui" (&rest pairs))
(declare-function reddigg-ui--key "reddigg-ui" (command fallback))
(declare-function reddigg-ui--image-caps "reddigg-ui" (win zoom fit))
(declare-function reddigg-ui--image-context "reddigg-ui" (post &optional url))
(declare-function reddigg-ui--image-entries "reddigg-ui" (post))
(declare-function reddigg-ui--image-full-p "reddigg-ui" (url))
(declare-function reddigg-ui--image-url-p "reddigg-ui" (url))
(declare-function reddigg-ui--image-wants-original-p "reddigg-ui" ())
(declare-function reddigg-ui--author-at-point "reddigg-ui" ())
(declare-function reddigg-ui--author-button "reddigg-ui" (name &optional face))
(declare-function reddigg-ui--comment-p "reddigg-ui" (thing))
(declare-function reddigg-ui--insert-comment-row "reddigg-ui" (thing seen))
(declare-function reddigg-ui--list-path "reddigg-ui" (sub sort scope after))
(declare-function reddigg-ui--mark-item "reddigg-ui" (beg end &rest props))
(declare-function reddigg-ui--original "reddigg-ui" (post url))
(declare-function reddigg-ui--permalink-at-point "reddigg-ui" ())
(declare-function reddigg-ui--save-ext "reddigg-ui" (url default))
(declare-function reddigg-ui--save-name "reddigg-ui" (post &optional suffix ext))
(declare-function reddigg-ui--video-url "reddigg-ui" (post))
(declare-function reddigg-ui--user-path "reddigg-ui" (user tab sort scope after))
(declare-function reddigg-ui-user-mode "reddigg-ui" ())
(declare-function reddigg-ui--note-entry "reddigg-ui" ())
(declare-function reddigg-ui--num "reddigg-ui" (n))
(declare-function reddigg-ui--original-url "reddigg-ui" (post url))
(declare-function reddigg-ui--page-buffers "reddigg-ui" ())
(declare-function reddigg-ui--picture-at-point "reddigg-ui" ())
(declare-function reddigg-ui--post-image-urls "reddigg-ui" (post))
(declare-function reddigg-ui--prefetch "reddigg-ui" (url))
(declare-function reddigg-ui--same-post-p "reddigg-ui" (a b))
(declare-function reddigg-ui-image-mode "reddigg-ui" ())
(declare-function reddigg-ui-list-mode "reddigg-ui" ())
(declare-function reddigg-ui-peek-image "reddigg-ui" ())
(declare-function reddigg-ui-peek-mode "reddigg-ui" ())
(declare-function reddigg-ui-post-mode "reddigg-ui" ())
(declare-function reddigg-ui-save-image "reddigg-ui" (&optional every))
(declare-function reddigg-ui-user-browse "reddigg-ui" ())
(declare-function reddigg-ui-quit "reddigg-ui" ())

(defun reddigg-ui-tests--require ()
  "Load the code under test."
  (require 'reddigg-ui))

;;;; fixtures

(defun reddigg-ui-tests--ht (&rest keys)
  "A hash table from the KEYS in pairs."
  (let ((h (make-hash-table :test 'equal)))
    (while keys (puthash (pop keys) (pop keys) h))
    h))

(defun reddigg-ui-tests--res (width)
  "A reddit preview resolution of WIDTH."
  (reddigg-ui-tests--ht "url" (format "https://preview.redd.it/x.png?width=%d" width)
                        "width" width "height" width))

(defun reddigg-ui-tests--post (id url resolutions)
  "A reddit post ID whose link is URL, with preview RESOLUTIONS."
  (reddigg-ui-tests--ht
   "id" id "title" (format "post %s" id) "url" url "is_gallery" nil
   "preview" (reddigg-ui-tests--ht
              "images" (vector (reddigg-ui-tests--ht
                                "resolutions" (vconcat resolutions)
                                "source" (reddigg-ui-tests--ht
                                          "url" "https://preview.redd.it/source.png"))))))

;;;; picking what to fetch

(ert-deftest reddigg-ui-tests-image-url-p ()
  (reddigg-ui-tests--require)
  (should (reddigg-ui--image-url-p "https://i.redd.it/a.jpg"))
  (should (reddigg-ui--image-url-p "https://preview.redd.it/a.png?width=640&s=x"))
  (should-not (reddigg-ui--image-url-p "https://www.reddit.com/r/x"))
  (should-not (reddigg-ui--image-url-p nil)))

(ert-deftest reddigg-ui-tests-post-image-prefers-preview ()
  "A post's own link is the original; the preview is what to fetch."
  (reddigg-ui-tests--require)
  (let ((post (reddigg-ui-tests--post "t1" "https://i.redd.it/t1.jpg"
                                      (list (reddigg-ui-tests--res 320)
                                            (reddigg-ui-tests--res 1080)))))
    (should (equal (reddigg-ui--post-image-urls post)
                   '("https://preview.redd.it/x.png?width=1080")))))

(ert-deftest reddigg-ui-tests-post-image-widest-preview-under-the-cap ()
  "The widest preview at or under `reddigg-ui-image-width', else the smallest."
  (reddigg-ui-tests--require)
  (let ((reddigg-ui-image-width 640)
        (post (reddigg-ui-tests--post "t2" "https://i.redd.it/t2.jpg"
                                      (list (reddigg-ui-tests--res 320)
                                            (reddigg-ui-tests--res 1080)))))
    (should (equal (reddigg-ui--post-image-urls post)
                   '("https://preview.redd.it/x.png?width=320")))))

(ert-deftest reddigg-ui-tests-post-image-without-preview ()
  "A link with no preview is used as it is; a self post has no image."
  (reddigg-ui-tests--require)
  (let ((post (reddigg-ui-tests--ht "id" "t3" "is_gallery" nil
                                     "url" "https://i.imgur.com/a.png"
                                     "preview" nil)))
    (should (equal (reddigg-ui--post-image-urls post)
                   '("https://i.imgur.com/a.png"))))
  (should-not (reddigg-ui--post-image-urls
               (reddigg-ui-tests--ht "id" "t4" "is_gallery" nil
                                      "is_self" t "url" "https://reddit.com/x"
                                      "preview" nil))))

(ert-deftest reddigg-ui-tests-gallery-prefers-preview-and-keeps-gifs ()
  "Gallery items come from `media_metadata': a preview, or the gif."
  (reddigg-ui-tests--require)
  (let* ((reddigg-ui-image-width 1080)
         (still (reddigg-ui-tests--ht
                 "e" "Image"
                 "p" (vector (reddigg-ui-tests--ht "u" "https://preview.redd.it/a-640.png" "x" 640)
                             (reddigg-ui-tests--ht "u" "https://preview.redd.it/a-2000.png" "x" 2000))
                 "s" (reddigg-ui-tests--ht "u" "https://i.redd.it/a.png")))
         (moving (reddigg-ui-tests--ht
                  "e" "AnimatedImage"
                  "p" (vector (reddigg-ui-tests--ht "u" "https://preview.redd.it/b-640.png" "x" 640))
                  "s" (reddigg-ui-tests--ht "gif" "https://i.redd.it/b.gif"
                                             "u" "https://i.redd.it/b.png")))
         (post (reddigg-ui-tests--ht
                "id" "g1"
                "gallery_data" (reddigg-ui-tests--ht
                                "items" (vector (reddigg-ui-tests--ht "media_id" "a")
                                                (reddigg-ui-tests--ht "media_id" "b")))
                "media_metadata" (reddigg-ui-tests--ht "a" still "b" moving))))
    (should (equal (reddigg-ui--gallery-urls post)
                   '("https://preview.redd.it/a-640.png" "https://i.redd.it/b.gif")))))

(ert-deftest reddigg-ui-tests-gallery-without-metadata ()
  "Without `media_metadata', reddigg.el's own gallery links are kept."
  (reddigg-ui-tests--require)
  (should-not (reddigg-ui--gallery-urls (reddigg-ui-tests--ht "id" "g2"))))

;;;; the viewer's list of images

(ert-deftest reddigg-ui-tests-same-post-p ()
  (reddigg-ui-tests--require)
  (let ((a (reddigg-ui-tests--ht "id" "x1"))
        (b (reddigg-ui-tests--ht "id" "x1"))
        (c (reddigg-ui-tests--ht "id" "x2")))
    (should (reddigg-ui--same-post-p a b))
    (should-not (reddigg-ui--same-post-p a c))
    (should-not (reddigg-ui--same-post-p a nil))))

(ert-deftest reddigg-ui-tests-image-context-by-id ()
  "A post's copy of the JSON still matches its listing entry, and the
rest of the listing's pictures follow it."
  (reddigg-ui-tests--require)
  (with-temp-buffer
    (reddigg-ui-list-mode)
    (let* ((p1 (reddigg-ui-tests--post "a" "https://i.redd.it/a.jpg"
                                       (list (reddigg-ui-tests--res 640))))
           (p2 (reddigg-ui-tests--post "b" "https://i.redd.it/b.jpg"
                                       (list (reddigg-ui-tests--res 640))))
           (p3 (reddigg-ui-tests--post "c" "https://i.redd.it/c.jpg"
                                       (list (reddigg-ui-tests--res 640))))
           (copy (reddigg-ui-tests--post "b" "https://i.redd.it/b.jpg"
                                         (list (reddigg-ui-tests--res 640)))))
      (setq reddigg-ui--posts (list p1 p2 p3))
      (let ((ctx (reddigg-ui--image-context copy)))
        (should (= (length (car ctx)) 3))
        (should (= (cdr ctx) 1))
        (should (reddigg-ui--same-post-p (nth 1 (nth (cdr ctx) (car ctx))) copy))))))

(ert-deftest reddigg-ui-tests-image-context-elsewhere ()
  "A post that is not in the listing only gets its own images."
  (reddigg-ui-tests--require)
  (with-temp-buffer
    (reddigg-ui-list-mode)
    (let ((p1 (reddigg-ui-tests--post "a" "https://i.redd.it/a.jpg"
                                      (list (reddigg-ui-tests--res 640))))
          (other (reddigg-ui-tests--post "z" "https://i.redd.it/z.jpg"
                                         (list (reddigg-ui-tests--res 640)))))
      (setq reddigg-ui--posts (list p1))
      (let ((ctx (reddigg-ui--image-context other)))
        (should (= (length (car ctx)) 1))
        (should (= (cdr ctx) 0))))))

;;;; originals: what the viewer fetches when asked for natural size

(ert-deftest reddigg-ui-tests-original-url-direct ()
  "The post's own link is the original behind the preview."
  (reddigg-ui-tests--require)
  (let ((post (reddigg-ui-tests--post "t1" "https://i.redd.it/t1.jpg"
                                      (list (reddigg-ui-tests--res 320)
                                            (reddigg-ui-tests--res 1080)))))
    (should (equal (reddigg-ui--original-url
                    post "https://preview.redd.it/x.png?width=1080")
                   "https://i.redd.it/t1.jpg"))
    ;; And the other way round: a post whose link is not an image keeps
    ;; reddit's own source as the bigger file.
    (let ((page (reddigg-ui-tests--ht
                 "id" "t5" "is_gallery" nil "url" "https://example.com/a"
                 "preview" (reddigg-ui-tests--ht
                            "images" (vector (reddigg-ui-tests--ht
                                              "resolutions" (vector (reddigg-ui-tests--res 640))
                                              "source" (reddigg-ui-tests--ht
                                                        "url" "https://preview.redd.it/src.png")))))))
      (should (equal (reddigg-ui--original-url
                      page "https://preview.redd.it/x.png?width=640")
                     "https://preview.redd.it/src.png")))))

(ert-deftest reddigg-ui-tests-original-url-gallery ()
  "A gallery's original is the i.redd.it file; a gif already is its own."
  (reddigg-ui-tests--require)
  (let* ((still (reddigg-ui-tests--ht
                 "m" "image/png"
                 "e" "Image"
                 "p" (vector (reddigg-ui-tests--ht "u" "https://preview.redd.it/a-640.png" "x" 640))
                 "s" (reddigg-ui-tests--ht "u" "https://i.redd.it/a.png")))
         (moving (reddigg-ui-tests--ht
                  "m" "image/gif"
                  "e" "AnimatedImage"
                  "p" (vector (reddigg-ui-tests--ht "u" "https://preview.redd.it/b-640.png" "x" 640))
                  "s" (reddigg-ui-tests--ht "gif" "https://i.redd.it/b.gif"
                                             "u" "https://i.redd.it/b.png")))
         (post (reddigg-ui-tests--ht
                "id" "g1"
                "is_gallery" t
                "gallery_data" (reddigg-ui-tests--ht
                                "items" (vector (reddigg-ui-tests--ht "media_id" "a")
                                                (reddigg-ui-tests--ht "media_id" "b")))
                "media_metadata" (reddigg-ui-tests--ht "a" still "b" moving))))
    (should (equal (reddigg-ui--original-url post "https://preview.redd.it/a-640.png")
                   "https://i.redd.it/a.png"))
    ;; The gif source is the biggest file reddit has for that item.
    (should-not (reddigg-ui--original-url post "https://i.redd.it/b.gif"))))

(ert-deftest reddigg-ui-tests-original-url-elsewhere ()
  "A picture the post does not own has no original here, and neither
has one that is already the biggest."
  (reddigg-ui-tests--require)
  (let ((post (reddigg-ui-tests--post "t6" "https://i.redd.it/t6.jpg"
                                      (list (reddigg-ui-tests--res 640)))))
    (should-not (reddigg-ui--original-url post "https://i.redd.it/zzz.jpg"))
    (should-not (reddigg-ui--original-url post nil))
    (should-not (reddigg-ui--original-url nil "https://i.redd.it/t6.jpg"))))

(ert-deftest reddigg-ui-tests-image-entries-carry-the-original ()
  (reddigg-ui-tests--require)
  (let* ((post (reddigg-ui-tests--post "t7" "https://i.redd.it/t7.jpg"
                                       (list (reddigg-ui-tests--res 1080))))
         (entry (car (reddigg-ui--image-entries post))))
    (should (= (length entry) 4))
    (should (equal (nth 0 entry) "https://preview.redd.it/x.png?width=1080"))
    (should (eq (nth 1 entry) post))
    (should (= (nth 2 entry) 1))
    (should (equal (nth 3 entry) "https://i.redd.it/t7.jpg"))))

(ert-deftest reddigg-ui-tests-image-context-starts-at-a-link ()
  "A picture linked in a comment is walked with the post's own, and a
link with no post behind it is walked alone."
  (reddigg-ui-tests--require)
  (with-temp-buffer
    (reddigg-ui-list-mode)
    (let* ((p1 (reddigg-ui-tests--post "a" "https://i.redd.it/a.jpg"
                                       (list (reddigg-ui-tests--res 640))))
           (p2 (reddigg-ui-tests--post "b" "https://i.redd.it/b.jpg"
                                       (list (reddigg-ui-tests--res 640))))
           (link "https://i.redd.it/in-a-comment.jpg"))
      (setq reddigg-ui--posts (list p1 p2))
      (let ((ctx (reddigg-ui--image-context p2 link)))
        (should (= (length (car ctx)) 3))
        (should (= (cdr ctx) 1))
        (should (equal (nth 0 (nth (cdr ctx) (car ctx))) link))))
    (let ((ctx (reddigg-ui--image-context nil "https://i.redd.it/alone.jpg")))
      (should (= (length (car ctx)) 1))
      (should (= (cdr ctx) 0))
      (should (equal (nth 0 (car (car ctx))) "https://i.redd.it/alone.jpg")))))

(ert-deftest reddigg-ui-tests-picture-at-point ()
  "I takes an image URL at point, the gallery image on show, or the
post's own picture; a link that is not an image means none of them."
  (reddigg-ui-tests--require)
  (let ((post (reddigg-ui-tests--post "t8" "https://i.redd.it/t8.jpg"
                                      (list (reddigg-ui-tests--res 640)))))
    (with-temp-buffer
      (reddigg-ui-post-mode)
      (setq reddigg-ui--post post
            reddigg-ui--gal-urls '("https://preview.redd.it/one.png"
                                  "https://preview.redd.it/two.png")
            reddigg-ui--gal-index 1)
      (let ((inhibit-read-only t))
        (insert "see https://i.redd.it/in-a-comment.jpg for it\n")
        (insert "or https://www.youtube.com/watch?v=x\n")
        (insert "plain words\n"))
      (goto-char (point-min))
      (search-forward "redd.it/in-a-comment")
      (should (equal (cdr (reddigg-ui--picture-at-point))
                     "https://i.redd.it/in-a-comment.jpg"))
      (should (eq (car (reddigg-ui--picture-at-point)) post))
      (goto-char (point-min))
      (search-forward "youtube")
      (should-not (cdr (reddigg-ui--picture-at-point)))
      ;; Nowhere near a link: the post's own picture.
      (goto-char (point-min))
      (search-forward "plain")
      (should (equal (cdr (reddigg-ui--picture-at-point))
                     "https://preview.redd.it/x.png?width=640"))
      ;; The image cell and its counter mean the gallery image on show.
      (let ((inhibit-read-only t))
        (insert "\n")
        (let ((beg (point)))
          (insert "x")
          (put-text-property beg (1+ beg) 'reddigg-ui-image t)))
      (goto-char (1- (point)))
      (should (equal (cdr (reddigg-ui--picture-at-point))
                     "https://preview.redd.it/two.png")))
    (with-temp-buffer
      (insert "https://i.redd.it/no-post.jpg")
      (goto-char 5)
      (let ((here (reddigg-ui--picture-at-point)))
        (should-not (car here))
        (should (equal (cdr here) "https://i.redd.it/no-post.jpg"))))))

(ert-deftest reddigg-ui-tests-image-wants-original ()
  "Only an entry with a bigger version, and only until it is asked for."
  (reddigg-ui-tests--require)
  (let ((post (reddigg-ui-tests--post "t9" "https://i.redd.it/t9.jpg"
                                      (list (reddigg-ui-tests--res 640)))))
    (with-temp-buffer
      (setq reddigg-ui--img-entries (list (list "p" post 1 "o") (list "q" post 1 nil))
            reddigg-ui--img-index 0
            reddigg-ui--img-want (make-hash-table :test 'equal))
      (should (reddigg-ui--image-wants-original-p))
      (puthash "p" t reddigg-ui--img-want)
      (should-not (reddigg-ui--image-wants-original-p))
      (should (reddigg-ui--image-full-p "p"))
      (setq reddigg-ui--img-index 1)
      (should-not (reddigg-ui--image-wants-original-p))
      (should-not (reddigg-ui--image-full-p "q")))))

(ert-deftest reddigg-ui-tests-gallery-label ()
  (reddigg-ui-tests--require)
  (with-temp-buffer
    (setq reddigg-ui--gal-urls '("a" "b" "c" "d") reddigg-ui--gal-index 1)
    (should (equal (reddigg-ui--gallery-label) "2/4 · RET view · [ ] cycle"))
    (setq reddigg-ui--gal-urls '("a") reddigg-ui--gal-index 0)
    (should (equal (reddigg-ui--gallery-label) "RET view"))))

;;;; size and look

(ert-deftest reddigg-ui-tests-image-caps ()
  (reddigg-ui-tests--require)
  (let ((win (selected-window)))
    (should (equal (reddigg-ui--image-caps win 1.0 t)
                   (cons (window-body-width win t)
                         (window-body-height win t))))
    (should (equal (reddigg-ui--image-caps win 2.0 t)
                   (cons (* 2 (window-body-width win t))
                         (* 2 (window-body-height win t)))))
    (should-not (reddigg-ui--image-caps win 1.0 nil))))

(ert-deftest reddigg-ui-tests-hints-are-clickable ()
  (reddigg-ui-tests--require)
  (let* ((s (reddigg-ui--hints (cons "q back" #'ignore)))
         (map (get-text-property 0 'local-map s)))
    (should (keymapp map))
    (should (eq (lookup-key map [header-line mouse-1]) #'ignore))
    (should (equal (substring-no-properties s) "q back"))))

;;;; xah-fly-keys' motion letters
;;
;; Stand-in motions: the tests must run without xah-fly-keys loaded.

(defconst reddigg-ui-tests-motions
  '(("s" . end-of-line) ("h" . backward-char) ("g" . ignore)
    ("t" . next-line) ("n" . forward-char))
  "What the config's `reddigg-ui-motion-keys' roughly is.")

(defun reddigg-ui-tests--binding (key)
  "What runs on KEY here."
  (lookup-key (current-local-map) (kbd key)))

(ert-deftest reddigg-ui-tests-motion-letters-move ()
  "A motion letter moves, and what the listing had on it moves aside."
  (reddigg-ui-tests--require)
  (let ((reddigg-ui-motion-keys reddigg-ui-tests-motions))
    (with-temp-buffer
      (reddigg-ui-list-mode)
      (should (eq (reddigg-ui-tests--binding "s") 'end-of-line))
      (should (eq (reddigg-ui-tests--binding "h") 'backward-char))
      (should (eq (reddigg-ui-tests--binding "g") 'ignore))
      (should (eq (reddigg-ui-tests--binding "t") 'next-line))
      ;; capital if free, else M-letter: S sorts, so save goes to M-s
      (should (eq (reddigg-ui-tests--binding "M-s") 'reddigg-ui-save-image))
      (should (eq (reddigg-ui-tests--binding "M-h") 'reddigg-ui-home))
      (should (eq (reddigg-ui-tests--binding "G") 'reddigg-ui-reload))
      (should (eq (reddigg-ui-tests--binding "S") 'reddigg-ui-sort))
      (should (eq (reddigg-ui-tests--binding "H") 'reddigg-ui-toggle-hide-seen))
      (should (eq (reddigg-ui-tests--binding "T") 'reddigg-ui-scope))
      (should (eq (reddigg-ui-tests--binding "o") 'reddigg-ui-browse))
      (should (eq (reddigg-ui-tests--binding "w") 'reddigg-ui-copy-link)))))

(ert-deftest reddigg-ui-tests-motion-capital-when-free ()
  "A post page keeps S for saving: nothing else wants it there."
  (reddigg-ui-tests--require)
  (let ((reddigg-ui-motion-keys reddigg-ui-tests-motions))
    (with-temp-buffer
      (reddigg-ui-post-mode)
      (should (eq (reddigg-ui-tests--binding "s") 'end-of-line))
      (should (eq (reddigg-ui-tests--binding "S") 'reddigg-ui-save-image))
      (should-not (reddigg-ui-tests--binding "M-s")))))

(ert-deftest reddigg-ui-tests-motion-keeps-the-rows ()
  "n/p stay the rows in a page, the pane's pictures; the viewer parts."
  (reddigg-ui-tests--require)
  (let ((reddigg-ui-motion-keys reddigg-ui-tests-motions))
    (with-temp-buffer
      (reddigg-ui-list-mode)
      (should (eq (reddigg-ui-tests--binding "n") 'reddigg-ui-next))
      (should (eq (reddigg-ui-tests--binding "p") 'reddigg-ui-prev)))
    (with-temp-buffer
      (reddigg-ui-peek-mode)
      (should (eq (reddigg-ui-tests--binding "n") 'reddigg-ui-peek-next))
      (should (eq (reddigg-ui-tests--binding "p") 'reddigg-ui-peek-prev))
      (should (eq (reddigg-ui-tests--binding "S") 'reddigg-ui-save-image)))
    (with-temp-buffer
      (reddigg-ui-image-mode)
      (should (eq (reddigg-ui-tests--binding "n") 'forward-char))
      (should (eq (reddigg-ui-tests--binding "N") 'reddigg-ui-image-pan-right))
      (should (eq (reddigg-ui-tests--binding "H") 'reddigg-ui-image-pan-left))
      (should (eq (reddigg-ui-tests--binding "G") 'reddigg-ui-image-gif))
      (should (eq (reddigg-ui-tests--binding "S") 'reddigg-ui-save-image))
      (should (eq (reddigg-ui-tests--binding "f") 'reddigg-ui-image-fit)))))

(ert-deftest reddigg-ui-tests-motion-off-keeps-the-pages ()
  "An Emacs without xah-fly-keys keeps every page its own keys."
  (reddigg-ui-tests--require)
  (let ((reddigg-ui-motion-keys nil))
    (with-temp-buffer
      (reddigg-ui-list-mode)
      (should (eq (reddigg-ui-tests--binding "s") 'reddigg-ui-save-image))
      (should (eq (reddigg-ui-tests--binding "h") 'reddigg-ui-home))
      (should (eq (reddigg-ui-tests--binding "g") 'reddigg-ui-reload))
      (should-not (reddigg-ui-tests--binding "M-s")))))

(ert-deftest reddigg-ui-tests-key-shows-the-displaced-key ()
  "The header line reads the key off the map, not a label written once."
  (reddigg-ui-tests--require)
  (let ((reddigg-ui-motion-keys (cons '("i" . mark-word) reddigg-ui-tests-motions)))
    (with-temp-buffer
      (reddigg-ui-list-mode)
      (should (equal (reddigg-ui--key #'reddigg-ui-save-image "s") "M-s"))
      (should (eq (reddigg-ui-tests--binding "i") 'mark-word))
      (should (eq (reddigg-ui-tests--binding "M-i") 'reddigg-ui-peek-image))
      (should (equal (reddigg-ui--key #'reddigg-ui-peek-image "i") "M-i")))
    (with-temp-buffer
      (reddigg-ui-post-mode)
      (should (equal (reddigg-ui--key #'reddigg-ui-save-image "s") "S"))
      (should (equal (reddigg-ui--key #'reddigg-ui-user-browse "x") "x")))))

(ert-deftest reddigg-ui-tests-animate-non-image ()
  "Anything that is not an image passes through untouched."
  (reddigg-ui-tests--require)
  (should-not (reddigg-ui--animate nil 1))
  (should (equal (reddigg-ui--animate "not an image" 1) "not an image")))

;;;; downloads: one per URL

(ert-deftest reddigg-ui-tests-ensure-file-existing ()
  "A file already on disk is handed over at once, without a request."
  (reddigg-ui-tests--require)
  (let* ((reddigg-ui-thumb-dir (make-temp-file "reddigg-thumbs" t))
         (url "https://example.invalid/x.png")
         (file (expand-file-name (md5 url) reddigg-ui-thumb-dir))
         (calls nil))
    (unwind-protect
        (progn
          (with-temp-file file (insert "bytes"))
          (reddigg-ui--ensure-file url (lambda (ok) (push ok calls)))
          (reddigg-ui--ensure-file url (lambda (ok) (push ok calls)))
          (should (equal calls '(t t)))
          (reddigg-ui--prefetch url)
          (should-not (gethash url reddigg-ui--inflight)))
      (delete-directory reddigg-ui-thumb-dir t))))

(ert-deftest reddigg-ui-tests-ensure-file-one-request ()
  "While a URL is in flight, later callers wait instead of asking again."
  (reddigg-ui-tests--require)
  (let* ((reddigg-ui-thumb-dir (make-temp-file "reddigg-thumbs" t))
         (url "https://example.invalid/y.png")
         (calls nil))
    (unwind-protect
        (progn
          (puthash url t reddigg-ui--inflight)
          (reddigg-ui--ensure-file url (lambda (ok) (push ok calls)))
          (reddigg-ui--ensure-file url (lambda (ok) (push ok calls)))
          (should-not calls)
          (should (= (length (gethash url reddigg-ui--waiters)) 2)))
      (remhash url reddigg-ui--inflight)
      (remhash url reddigg-ui--waiters)
      (delete-directory reddigg-ui-thumb-dir t))))

;;;; text

(ert-deftest reddigg-ui-tests-format-body ()
  (reddigg-ui-tests--require)
  (let ((quote-face (get-text-property 0 'face (reddigg-ui--format-body "> quoted")))
        (code-face (get-text-property 2 'face (reddigg-ui--format-body "a `b` c")))
        (plain (reddigg-ui--format-body "just text")))
    (should (eq quote-face 'reddigg-ui-quote))
    (should (eq code-face 'reddigg-ui-code))
    (should (equal plain "just text"))))

(ert-deftest reddigg-ui-tests-numbers ()
  (reddigg-ui-tests--require)
  (should (equal (reddigg-ui--num 999) "999"))
  (should (equal (reddigg-ui--num 1500) "1.5k"))
  (should (equal (reddigg-ui--num 12345) "12k"))
  (should (equal (reddigg-ui--num nil) "-"))
  (should (equal (reddigg-ui--age nil) "?")))

;;;; quitting

(ert-deftest reddigg-ui-tests-page-buffers-finds-every-mode ()
  "The pages, the pane and the viewer are all reddigg buffers."
  (reddigg-ui-tests--require)
  (let ((page (get-buffer-create "*reddigg-tests page*"))
        (pane (get-buffer-create "*reddigg-tests pane*"))
        (viewer (get-buffer-create "*reddigg-tests viewer*"))
        (other (get-buffer-create "*reddigg-tests other*")))
    (unwind-protect
        (progn
          (with-current-buffer page (reddigg-ui-list-mode))
          (with-current-buffer pane (reddigg-ui-peek-mode))
          (with-current-buffer viewer (reddigg-ui-image-mode))
          (let ((found (reddigg-ui--page-buffers)))
            (should (memq page found))
            (should (memq pane found))
            (should (memq viewer found))
            (should-not (memq other found))))
      (dolist (b (list page pane viewer other))
        (when (buffer-live-p b) (kill-buffer b))))))

(ert-deftest reddigg-ui-tests-note-entry-keeps-the-first-frame ()
  "Entering reddigg again inside itself keeps the frame from before."
  (reddigg-ui-tests--require)
  (let ((page (get-buffer-create "*reddigg-tests page*")))
    (unwind-protect
        (progn
          (setq reddigg-ui--entry-config 'first)
          (with-current-buffer page (reddigg-ui-list-mode))
          (reddigg-ui--note-entry)
          (should (eq reddigg-ui--entry-config 'first))
          (kill-buffer page)
          (reddigg-ui--note-entry)
          (should (window-configuration-p reddigg-ui--entry-config)))
      (when (buffer-live-p page) (kill-buffer page))
      (setq reddigg-ui--entry-config nil))))

(ert-deftest reddigg-ui-tests-quit-kills-and-restores ()
  "q kills the pages and puts the frame back where it was."
  (reddigg-ui-tests--require)
  (let ((other (get-buffer-create "*reddigg-tests other*"))
        (page (get-buffer-create "*reddigg-tests page*")))
    (unwind-protect
        (save-window-excursion
          (switch-to-buffer other)
          (reddigg-ui--note-entry)
          (with-current-buffer page (reddigg-ui-list-mode))
          (switch-to-buffer page)
          (reddigg-ui-quit)
          (should-not (buffer-live-p page))
          (should (eq (window-buffer) other))
          (should-not reddigg-ui--entry-config))
      (dolist (b (list page other))
        (when (buffer-live-p b) (kill-buffer b)))
      (setq reddigg-ui--entry-config nil))))

(ert-deftest reddigg-ui-tests-quit-without-a-frame ()
  "Without a saved frame the page goes and the window shows something else."
  (reddigg-ui-tests--require)
  (let ((page (get-buffer-create "*reddigg-tests page*"))
        (other (get-buffer-create "*reddigg-tests other*")))
    (unwind-protect
        (save-window-excursion
          (switch-to-buffer other)
          (switch-to-buffer page)
          (with-current-buffer page (reddigg-ui-list-mode))
          (setq reddigg-ui--entry-config nil)
          (reddigg-ui-quit)
          (should-not (buffer-live-p page))
          (should-not (derived-mode-p 'reddigg-ui-mode)))
      (dolist (b (list page other))
        (when (buffer-live-p b) (kill-buffer b)))
      (setq reddigg-ui--entry-config nil))))

;;;; user pages

(ert-deftest reddigg-ui-tests-user-path-sorts-as-a-query ()
  "A user listing takes sort and scope in the query, not as a segment."
  (reddigg-ui-tests--require)
  (let ((reddigg-ui-limit 40))
    (should (equal (reddigg-ui--user-path "spez" 'submitted 'hot 'week nil)
                   "/user/spez/submitted.json?raw_json=1&limit=40"))
    (should (equal (reddigg-ui--user-path "spez" 'submitted 'new 'week nil)
                   "/user/spez/submitted.json?raw_json=1&limit=40&sort=new"))
    (should (equal (reddigg-ui--user-path "spez" 'comments 'top 'year "t1_x")
                   "/user/spez/comments.json?raw_json=1&limit=40&sort=top&t=year&after=t1_x"))))

(ert-deftest reddigg-ui-tests-list-path-branches-on-the-user ()
  "The same listing code builds a sub's path or a user's."
  (reddigg-ui-tests--require)
  (let ((reddigg-ui-limit 40))
    (with-temp-buffer
      (setq reddigg-ui--user "spez" reddigg-ui--tab 'comments)
      (should (equal (reddigg-ui--list-path "emacs" 'hot 'week nil)
                     "/user/spez/comments.json?raw_json=1&limit=40")))
    (with-temp-buffer
      (setq reddigg-ui--user nil)
      (should (equal (reddigg-ui--list-path "emacs" 'top 'year nil)
                     "/r/emacs/top.json?raw_json=1&limit=40&t=year")))))

(ert-deftest reddigg-ui-tests-comment-p ()
  "A t1 has a body and no title; a profile post looks like any other t3."
  (reddigg-ui-tests--require)
  (should (reddigg-ui--comment-p (reddigg-ui-tests--ht "body" "hi" "author" "x")))
  (should (reddigg-ui--comment-p (reddigg-ui-tests--ht "link_title" "L" "id" "c1")))
  (should-not (reddigg-ui--comment-p (reddigg-ui-tests--ht "title" "t" "body" "b")))
  (should-not (reddigg-ui--comment-p nil)))

(ert-deftest reddigg-ui-tests-author-button-makes-a-link ()
  (reddigg-ui-tests--require)
  (let ((b (reddigg-ui--author-button "bob")))
    (should (equal b "u/bob"))
    (should (equal (get-text-property 0 'reddigg-ui-author-name b) "bob"))
    (should (keymapp (get-text-property 0 'keymap b))))
  (let ((d (reddigg-ui--author-button "[deleted]")))
    (should (equal d "u/[deleted]"))
    (should-not (get-text-property 0 'keymap d)))
  (should-not (reddigg-ui--author-button nil)))

(ert-deftest reddigg-ui-tests-permalink-and-author-at-point ()
  "On a comment the link is that comment's, elsewhere the post's."
  (reddigg-ui-tests--require)
  (with-temp-buffer
    (reddigg-ui-post-mode)
    (setq buffer-read-only nil)
    (setq reddigg-ui--post (reddigg-ui-tests--ht "permalink" "/r/x/comments/1/a/"
                                                  "author" "alice"))
    (insert "the post body\n")
    (let ((b (point)))
      (insert "u/bob 2h\n")
      (reddigg-ui--mark-item b (point) 'reddigg-ui-cid "c1"
                             'reddigg-ui-cdata
                             (reddigg-ui-tests--ht "permalink" "/r/x/comments/1/a/c1/"
                                                   "author" "bob"))
      (insert "a comment\n"))
    (goto-char (point-max))
    (forward-line -1)
    (should (equal (reddigg-ui--permalink-at-point) "/r/x/comments/1/a/c1/"))
    (should (equal (reddigg-ui--author-at-point) "bob"))
    (goto-char (point-min))
    (should (equal (reddigg-ui--permalink-at-point) "/r/x/comments/1/a/"))
    (should (equal (reddigg-ui--author-at-point) "alice"))))

(ert-deftest reddigg-ui-tests-insert-comment-row ()
  "A comment row is its body's first line, the author and the thread."
  (reddigg-ui-tests--require)
  (with-temp-buffer
    (reddigg-ui-user-mode)
    (setq buffer-read-only nil)
    (let ((thing (reddigg-ui-tests--ht
                  "id" "c1" "author" "bob" "score" 3
                  "body" "line one\nline two"
                  "permalink" "/r/x/comments/1/a/c1/"
                  "link_title" "the thread" "subreddit" "emacs"
                  "created_utc" (- (float-time) 3600))))
      (reddigg-ui--insert-comment-row thing nil)
      (should (eq (get-text-property (point-min) 'reddigg-ui-comment) thing))
      (should (string-match-p "line one" (buffer-string)))
      (should-not (string-match-p "line two" (buffer-string)))
      (should (string-match-p "u/bob" (buffer-string)))
      (should (string-match-p "the thread" (buffer-string)))
      (should (string-match-p "r/emacs" (buffer-string))))))

;;;; saving

(ert-deftest reddigg-ui-tests-video-url-prefers-dash ()
  "The DASH manifest carries sound and is what answers 200; HLS is 403."
  (reddigg-ui-tests--require)
  (let ((post (reddigg-ui-tests--ht
               "id" "v1" "is_self" nil "post_hint" "rich:video" "url" "https://v.redd.it/x"
               "secure_media"
               (reddigg-ui-tests--ht
                "reddit_video"
                (reddigg-ui-tests--ht "dash_url" "https://v.redd.it/x/DASHPlaylist.mpd"
                                      "hls_url" "https://v.redd.it/x/HLSPlaylist.m3u8"
                                      "fallback_url" "https://v.redd.it/x/CMAF_720.mp4")))))
    (should (equal (reddigg-ui--video-url post) "https://v.redd.it/x/DASHPlaylist.mpd")))
  ;; a youtube link is played as it is
  (should (equal (reddigg-ui--video-url
                  (reddigg-ui-tests--ht "id" "v2" "post_hint" "rich:video"
                                        "url" "https://www.youtube.com/watch?v=x"))
                 "https://www.youtube.com/watch?v=x")))

(ert-deftest reddigg-ui-tests-save-ext ()
  (reddigg-ui-tests--require)
  (should (equal (reddigg-ui--save-ext "https://i.redd.it/a.jpg" "jpg") "jpg"))
  (should (equal (reddigg-ui--save-ext "https://preview.redd.it/a.png?width=640&s=x" "jpg")
                 "png"))
  (should (equal (reddigg-ui--save-ext "https://preview.redd.it/a.jpeg" "jpg") "jpg"))
  (should (equal (reddigg-ui--save-ext "https://v.redd.it/x/DASH_720.mp4?source=fallback"
                                       "mp4")
                 "mp4"))
  (should (equal (reddigg-ui--save-ext "https://www.reddit.com/r/x" "jpg") "jpg"))
  (should (equal (reddigg-ui--save-ext nil "jpg") "jpg")))

(ert-deftest reddigg-ui-tests-save-name ()
  "A title is made safe, kept short, and told apart by the post id."
  (reddigg-ui-tests--require)
  (let ((post (reddigg-ui-tests--ht "id" "abc1" "title" "A/B: the \"best\"?")))
    (should (equal (reddigg-ui--save-name post nil "jpg") "A B the best [abc1].jpg"))
    (should (equal (reddigg-ui--save-name post 2 "png") "A B the best [abc1]-2.png")))
  (should (equal (reddigg-ui--save-name
                  (reddigg-ui-tests--ht "id" "c9" "link_title" "a comment") nil "jpg")
                 "a comment [c9].jpg"))
  (let* ((long (make-string 200 ?x))
         (name (reddigg-ui--save-name (reddigg-ui-tests--ht "id" "z" "title" long) nil "jpg")))
    (should (<= (length name) 80))
    (should (string-suffix-p " [z].jpg" name)))
  (should (equal (reddigg-ui--save-name (reddigg-ui-tests--ht "id" "n" "title" "   ") nil "jpg")
                 "reddit [n].jpg")))

(ert-deftest reddigg-ui-tests-save-takes-the-original ()
  "Saving a picture on screen saves the file behind the preview."
  (reddigg-ui-tests--require)
  (let* ((post (reddigg-ui-tests--post "s1" "https://i.redd.it/s1.jpg"
                                       (list (reddigg-ui-tests--res 1080))))
         (shown (car (reddigg-ui--post-image-urls post))))
    (should (equal shown "https://preview.redd.it/x.png?width=1080"))
    (should (equal (reddigg-ui--original post shown) "https://i.redd.it/s1.jpg"))
    ;; a URL the post does not own has no original: it is what it is
    (should (equal (reddigg-ui--original post "https://i.imgur.com/z.png")
                   "https://i.imgur.com/z.png"))))

(provide 'reddigg-ui-tests)
;;; reddigg-ui-tests.el ends here
