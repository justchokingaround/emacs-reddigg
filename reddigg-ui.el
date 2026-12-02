;;; reddigg-ui.el --- Modeless reader UI for reddigg -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Ivan
;; Package-Requires: ((emacs "29.1") (ht "2.3"))

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;;; Commentary:

;; Replaces reddigg's three org buffers with plain buffers that have
;; their own single-letter keymap (no org markup, no elisp links):
;;
;;   home      your account's subscriptions (cached) with their icons
;;   listing   one sub (or the front page): a thumbnail, the title and
;;             score / author / age / comments per post; sort and scope
;;             keys, "load more", seen posts dimmed or hidden
;;   post      the post with its image, then the comment tree with TAB
;;             folding and working "more replies"; it takes the WHOLE
;;             FRAME while you read it and n/p walk the listing's posts
;;
;; The transport is reddigg.el's server chain (`reddigg-server-url', the
;; token file, the userscript in a logged-in tab); requests are async so
;; a slow tab never freezes Emacs.  Images and thumbnails come straight
;; from reddit's CDN (the signed preview URLs work without the tab, no
;; server action needed) and are cached on disk.
;;
;; Keys -- n/p next/previous row (t/c stay xah's line motion), RET open,
;; q or l back, g reload, h home, v play the video in mpv, o browser,
;; w copy the reddit link, i show the post's image, ? keys.  Listing:
;; s sort, T scope, > more posts, H hide seen.  Post: TAB folds a
;; comment thread, S-TAB unfolds/refolds all, RET loads "+N more
;; replies" or follows a link, n/p walk the posts of the listing.
;;
;; Read state: opened posts and every comment shown are written to
;; `reddigg-ui-seen-file'; seen posts are dimmed in listings (H hides
;; them) and, in a post read before, comments that are new since then
;; start with a *.
;;
;; Not here yet (see the notes file): voting, replying, editing,
;; submitting, search, user pages, saved, inbox.  Row thumbnails are
;; still images even for gifs (an animated strip of forty gifs is a
;; redisplay cost nobody wants); the gif animates in the post.

;;; Code:

(require 'reddigg)
(require 'ht)
(require 'subr-x)
(require 'seq)
(require 'cl-lib)
(require 'url)
(require 'goto-addr)
(require 'text-property-search)

(declare-function reddigg--normalize-thing "reddigg")
(declare-function reddigg--nest-things "reddigg")
(declare-function reddigg--gallery-urls "reddigg")

(defgroup reddigg-ui nil "Modeless reddit reader." :group 'reddigg)

(defcustom reddigg-ui-pinned '("popular" "all")
  "Subs shown at the top of the home page, above the subscriptions."
  :type '(repeat string))

(defcustom reddigg-ui-cache-file
  (expand-file-name "reddigg/subs.eld"
                    (or (getenv "XDG_CACHE_HOME") "~/.cache"))
  "Where the account's subscription list is cached."
  :type 'file)

(defcustom reddigg-ui-cache-ttl (* 24 3600)
  "Seconds the cached subscription list stays fresh."
  :type 'integer)

(defcustom reddigg-ui-thumb-dir
  (expand-file-name "reddigg/thumbs"
                    (or (getenv "XDG_CACHE_HOME") "~/.cache"))
  "Where post thumbnails and sub icons are cached, one file per URL."
  :type 'directory)

(defcustom reddigg-ui-seen-file
  (expand-file-name "~/org/.reddigg-seen")
  "File of seen post and comment ids, one per line (append-only)."
  :type 'file)

(defcustom reddigg-ui-limit 40 "Posts per listing page." :type 'integer)

(defcustom reddigg-ui-thumb-width 140
  "Pixel width of a row's thumbnail cell."
  :type 'integer)

(defcustom reddigg-ui-thumb-height 100
  "Pixel height of a row's empty thumbnail cell."
  :type 'integer)

(defcustom reddigg-ui-thumb-gap 10
  "Pixels between a row's thumbnail and its text."
  :type 'integer)

(defcustom reddigg-ui-image-width 640
  "Maximum pixel width of the post page's image."
  :type 'integer)

(defcustom reddigg-ui-icon-size 20
  "Pixel size of the sub icons on the home page."
  :type 'integer)

(defcustom reddigg-ui-player-function #'reddigg-ui--mpv
  "Function called with a URL to play a video."
  :type 'function)

;;;; faces
;;
;; Plain, theme-following defaults; ~/.emacs.d/modules/11-apps.el repaints
;; them in the cyberpunk palette for the kiroshi themes.

(defface reddigg-ui-title '((t :inherit bold)) "Post title.")
(defface reddigg-ui-seen '((t :inherit shadow)) "Title of an already read post.")
(defface reddigg-ui-meta '((t :inherit shadow)) "Score, author, age, counts.")
(defface reddigg-ui-sub '((t :inherit font-lock-keyword-face)) "Sub names.")
(defface reddigg-ui-author '((t :inherit font-lock-function-name-face)) "Authors.")
(defface reddigg-ui-score '((t :inherit font-lock-string-face)) "Scores.")
(defface reddigg-ui-new '((t :inherit warning)) "New comment marker.")
(defface reddigg-ui-quote '((t :inherit font-lock-comment-face :slant italic)) "Quotes.")
(defface reddigg-ui-code '((t :inherit fixed-pitch :background "gray20")) "Code.")
(defface reddigg-ui-heading '((t :inherit (bold font-lock-type-face))) "Headings.")
(defface reddigg-ui-media '((t :inherit font-lock-constant-face)) "Media tags and keys.")
(defface reddigg-ui-thumb
  '((t :background "gray15" :box (:line-width 1 :color "gray30")))
  "Empty thumbnail cell.")
(defface reddigg-ui-icon '((t :background "gray15")) "Sub icon cell.")
(defface reddigg-ui-rule '((t :inherit shadow :strike-through t)) "Rules and separators.")
(defface reddigg-ui-header '((t :inherit bold)) "Header line of a page.")
(defface reddigg-ui-header-dim '((t :inherit shadow)) "Header line's hints.")
(defface reddigg-ui-bar-1 '((t :inherit outline-1)) "Thread depth bar.")
(defface reddigg-ui-bar-2 '((t :inherit outline-2)) "Thread depth bar.")
(defface reddigg-ui-bar-3 '((t :inherit outline-3)) "Thread depth bar.")
(defface reddigg-ui-bar-4 '((t :inherit outline-4)) "Thread depth bar.")

;;;; small helpers

(defun reddigg-ui--age (epoch)
  "Short age string for EPOCH seconds."
  (if (not (numberp epoch)) "?"
    (let ((d (max 0 (- (float-time) epoch))))
      (cond ((< d 3600) (format "%dm" (/ d 60)))
            ((< d 86400) (format "%dh" (/ d 3600)))
            ((< d (* 30 86400)) (format "%dd" (/ d 86400)))
            ((< d (* 365 86400)) (format "%dmo" (/ d (* 30 86400))))
            (t (format "%dy" (/ d (* 365 86400))))))))

(defun reddigg-ui--num (n)
  "Compact number string for N."
  (cond ((not (numberp n)) "-")
        ((>= n 10000) (format "%dk" (/ n 1000)))
        ((>= n 1000) (format "%.1fk" (/ n 1000.0)))
        (t (number-to-string n))))

(defun reddigg-ui--duration (secs)
  "m:ss for SECS."
  (if (numberp secs) (format "%d:%02d" (/ secs 60) (% secs 60)) ""))

(defun reddigg-ui--get-in (obj &rest keys)
  "Walk hash tables and vectors in OBJ by KEYS (strings or integers)."
  (dolist (k keys obj)
    (setq obj (cond ((null obj) nil)
                    ((and (hash-table-p obj) (stringp k)) (gethash k obj))
                    ((and (vectorp obj) (integerp k) (< k (length obj))) (aref obj k))
                    (t nil)))))

(defun reddigg-ui--list (v) "Vector V as a list." (append v nil))

(defun reddigg-ui--px (n)
  "A space that is N pixels wide."
  (propertize " " 'display (list 'space :width (list (max 1 (round n))))))

(defun reddigg-ui--text-column ()
  "Pixel x where a row's text starts."
  (+ reddigg-ui-thumb-width reddigg-ui-thumb-gap))

;;;; seen state

(defvar reddigg-ui--seen nil "Hash table of seen ids, loaded lazily.")

(defun reddigg-ui--seen-table ()
  (or reddigg-ui--seen
      (setq reddigg-ui--seen
            (let ((h (make-hash-table :test 'equal))
                  (f (expand-file-name reddigg-ui-seen-file)))
              (when (file-readable-p f)
                (with-temp-buffer
                  (insert-file-contents f)
                  (dolist (l (split-string (buffer-string) "\n" t)) (puthash l t h))))
              h))))

(defun reddigg-ui--seen-p (id) (and id (gethash id (reddigg-ui--seen-table))))

(defun reddigg-ui--mark-seen (ids)
  "Remember IDS as seen, appending the new ones to the file."
  (let (new)
    (dolist (id ids)
      (when (and id (not (reddigg-ui--seen-p id)))
        (puthash id t (reddigg-ui--seen-table))
        (push id new)))
    (when new
      (let ((f (expand-file-name reddigg-ui-seen-file)))
        (make-directory (file-name-directory f) t)
        (write-region (concat (mapconcat #'identity (nreverse new) "\n") "\n")
                      nil f 'append 'quiet)))))

;;;; transport

(defun reddigg-ui--get (path ok &optional fail)
  "Fetch reddit PATH through the server, async.
Call OK with the result, or FAIL with a message string."
  (let* ((url (format "%s/get?path=%s" reddigg-server-url (url-hexify-string path)))
         (url-request-method "GET")
         (url-request-extra-headers `(("X-Bridge-Token" . ,(reddigg--token))))
         (fail (or fail (lambda (m) (message "reddigg: %s" m))))
         (done nil) timer buf)
    (setq buf
          (url-retrieve
           url
           (lambda (status)
             (unless done
               (setq done t)
               (when timer (cancel-timer timer))
               (let ((resp (current-buffer)) result err)
                 (goto-char (point-min))
                 (let* ((code (and (looking-at "HTTP/[0-9.]+ \\([0-9]+\\)")
                                   (string-to-number (match-string 1))))
                        (data (and (re-search-forward "\r?\n\r?\n" nil t)
                                   (ignore-errors
                                     (reddigg--parse-json-string
                                      (decode-coding-string
                                       (buffer-substring-no-properties (point) (point-max))
                                       'utf-8))))))
                   (if (and code (<= 200 code 299) (hash-table-p data))
                       (setq result (gethash "result" data))
                     (setq err (or (and (hash-table-p data) (gethash "error" data))
                                   (plist-get status :error)
                                   (format "HTTP %s from server" (or code "?"))))))
                 (kill-buffer resp)
                 (condition-case e
                     (if err (funcall fail (format "%s" err)) (funcall ok result))
                   (error (message "reddigg: %s" (error-message-string e)))))))
           nil t t))
    (setq timer
          (run-at-time reddigg-request-timeout nil
                       (lambda ()
                         (unless done
                           (setq done t)
                           (when (buffer-live-p buf)
                             (let ((p (get-buffer-process buf))) (when p (delete-process p)))
                             (kill-buffer buf))
                           (funcall fail "request timed out")))))
    buf))

;;;; image cache
;;
;; Reddit's CDN answers these signed URLs without the browser tab, so
;; thumbnails, icons and the post's picture are fetched here directly.
;; The bytes are kept on disk under `reddigg-ui-thumb-dir' (one file per
;; URL, named by its md5) so a reload or a restart shows them at once.

(defvar reddigg-ui--image-mem (make-hash-table :test 'equal) "URL -> image.")

(defun reddigg-ui--image-file (url)
  (expand-file-name (md5 url) reddigg-ui-thumb-dir))

(defun reddigg-ui--make-image (file &rest props)
  "An image from FILE with PROPS (`:max-width' / `:max-height'), or nil.
Never signals: a file Emacs cannot decode (a truncated download, an HTML
error page) gives nil, not an error out of a process filter."
  (condition-case nil
      (let ((img (apply #'create-image file nil nil props)))
        (when (and img (image-multi-frame-p img))
          ;; GIFs animate where they are shown, from the first frame.
          (image-animate img nil t))
        img)
    (error nil)))

;; Fetches are queued: a listing asks for forty thumbnails at once, and
;; forty simultaneous TLS handshakes, filters and image decodes inside
;; one redisplay-sensitive daemon is what this file must not do.  At most
;; `reddigg-ui-max-fetches' run; the rest wait their turn.  Every slot is
;; freed by a timer too, so a stalled connection cannot hold one forever.

(defcustom reddigg-ui-max-fetches 4
  "Image downloads in flight at the same time."
  :type 'integer)

(defvar reddigg-ui--fetch-queue nil "Pending download thunks, oldest last.")
(defvar reddigg-ui--fetch-active 0 "Downloads in flight.")

(defun reddigg-ui--fetch-pump ()
  "Start queued downloads while there is a free slot."
  (while (and reddigg-ui--fetch-queue
              (< reddigg-ui--fetch-active reddigg-ui-max-fetches))
    (let ((job (car (last reddigg-ui--fetch-queue))))
      (setq reddigg-ui--fetch-queue (butlast reddigg-ui--fetch-queue))
      (cl-incf reddigg-ui--fetch-active)
      (condition-case nil (funcall job)
        (error (setq reddigg-ui--fetch-active
                     (max 0 (1- reddigg-ui--fetch-active))))))))

(defun reddigg-ui--download (url file done)
  "Download URL into FILE, then call DONE with non-nil on success.
Runs inside a queue slot; DONE is called exactly once, outside any
process filter, and may not signal."
  (let* ((finished nil) timer buf
         (finish (lambda (ok)
                   (unless finished
                     (setq finished t)
                     (when timer (cancel-timer timer))
                     (when (buffer-live-p buf)
                       (let ((p (get-buffer-process buf)))
                         (when p (delete-process p)))
                       (kill-buffer buf))
                     (setq reddigg-ui--fetch-active
                           (max 0 (1- reddigg-ui--fetch-active)))
                     ;; Leave the filter before doing anything else.
                     (run-at-time 0 nil
                                  (lambda ()
                                    (condition-case nil (funcall done ok) (error nil))
                                    (reddigg-ui--fetch-pump)))))))
    (setq timer (run-at-time 25 nil (lambda () (funcall finish nil))))
    (setq buf
          (condition-case nil
              (url-retrieve
               url
               (lambda (status)
                 (let ((ok nil) (data nil))
                   (condition-case nil
                       (progn
                         (unless (plist-get status :error)
                           (goto-char (point-min))
                           (when (re-search-forward "\r?\n\r?\n" nil t)
                             (setq data (buffer-substring-no-properties
                                         (point) (point-max)))))
                         (when (and data (> (length data) 100))
                           (make-directory (file-name-directory file) t)
                           (let ((coding-system-for-write 'binary))
                             (write-region data nil file nil 'quiet))
                           (setq ok t)))
                     (error nil))
                   (funcall finish ok)))
               nil t t)
            (error nil)))
    (unless buf (funcall finish nil))))

(defun reddigg-ui--fetch-image (url cb &rest props)
  "Get URL's image made with PROPS and call CB with it, or with nil.
Images already on disk are not fetched again.  CB never runs inside a
process filter and a signal in it is swallowed."
  (let* ((key (cons url props))
         (file (reddigg-ui--image-file url))
         (deliver (lambda (img)
                    (condition-case err (funcall cb img)
                      (error (message "reddigg: image callback: %s"
                                      (error-message-string err)))))))
    (cond
     ((gethash key reddigg-ui--image-mem)
      (funcall deliver (gethash key reddigg-ui--image-mem)))
     ((file-readable-p file)
      (let ((img (apply #'reddigg-ui--make-image file props)))
        (when img (puthash key img reddigg-ui--image-mem))
        (funcall deliver img)))
     (t
      (push (lambda ()
              (reddigg-ui--download
               url file
               (lambda (ok)
                 (let ((img (and ok (apply #'reddigg-ui--make-image file props))))
                   (when img (puthash key img reddigg-ui--image-mem))
                   (funcall deliver img)))))
            reddigg-ui--fetch-queue)
      (reddigg-ui--fetch-pump)))))

;; Show it.  The cell is one character whose display is a placeholder
;; space of the cell's size until the image arrives; the image then takes
;; its place and the gap after it is re-measured so the text column stays
;; where it was, whatever aspect ratio reddit served.

(defun reddigg-ui--insert-cell (width height gap)
  "Insert a thumbnail cell WIDTHxHEIGHT with GAP pixels after it.
Return a plist (:beg :gap :id) of markers and this cell's identity."
  (let* ((id (gensym "reddigg-cell"))
         (beg (point-marker)))
    (insert (propertize " "
                        'display (list 'space :width (list width)
                                       :height (list height))
                        'face 'reddigg-ui-thumb
                        'reddigg-ui-cell id))
    (let ((gap-marker (point-marker)))
      (insert (reddigg-ui--px gap))
      (list :beg beg :gap gap-marker :id id))))

(defun reddigg-ui--image-width-px (img buffer)
  "Pixel width of IMG, measured on BUFFER's frame; 0 when it cannot be."
  (condition-case nil
      (car (image-size img t (let ((w (get-buffer-window buffer t)))
                               (if w (window-frame w) (selected-frame)))))
    (error 0)))

(defun reddigg-ui--show-image-in-cell (cell url column &rest props)
  "Put URL's image in CELL, the cell plus gap ending at COLUMN pixels.
Does nothing when the row was redrawn meanwhile (the cell is found by
its own identity, not by position)."
  (apply #'reddigg-ui--fetch-image
   url
   (lambda (img)
     (when (and img (marker-buffer (plist-get cell :beg)))
       (with-current-buffer (marker-buffer (plist-get cell :beg))
         (let* ((beg (plist-get cell :beg))
                (gap (plist-get cell :gap))
                (inhibit-read-only t))
           (when (and (< beg (point-max))
                      (eq (get-text-property beg 'reddigg-ui-cell)
                          (plist-get cell :id)))
             ;; The image takes the placeholder's place, and the gap shrinks
             ;; or grows so the text keeps its column.
             (put-text-property beg (1+ beg) 'display img)
             (when (and gap (< gap (point-max)))
               (put-text-property
                gap (1+ gap) 'display
                (list 'space :width
                      (list (max 1 (- column (reddigg-ui--image-width-px
                                              img (marker-buffer beg)))))))))))))
   props))

(defun reddigg-ui--insert-thumb (url)
  "Insert the row thumbnail cell for URL (nil: an empty cell)."
  (let ((cell (reddigg-ui--insert-cell reddigg-ui-thumb-width
                                       reddigg-ui-thumb-height
                                       reddigg-ui-thumb-gap)))
    (when url
      (reddigg-ui--show-image-in-cell cell url (reddigg-ui--text-column)
                                      :max-width reddigg-ui-thumb-width
                                      :max-height reddigg-ui-thumb-height))
    cell))

(defun reddigg-ui--thumb-spec (post)
  "Return (URL WIDTH HEIGHT) for POST's row thumbnail, or nil."
  (when post
    (let* ((img (reddigg-ui--get-in post "preview" "images" 0))
           (res (and img (reddigg-ui--list (gethash "resolutions" img))))
           (pick (or (seq-find (lambda (r) (>= (or (gethash "width" r) 0)
                                               reddigg-ui-thumb-width))
                               res)
                     (car (last res)))))
      (cond
       (pick (list (gethash "url" pick) (gethash "width" pick) (gethash "height" pick)))
       ((eq (gethash "is_gallery" post) t)
        (when-let* ((url (car (reddigg--gallery-urls post))))
          (list url reddigg-ui-thumb-width reddigg-ui-thumb-height)))))))

;;;; text formatting

(defun reddigg-ui--format-body (text)
  "TEXT with quote, code and heading lines highlighted in place."
  (let ((in-fence nil) out)
    (dolist (line (split-string (or text "") "\n"))
      (push
       (cond
        ((string-match-p "\\`\\s-*```" line)
         (setq in-fence (not in-fence))
         (propertize line 'face 'reddigg-ui-code))
        (in-fence (propertize line 'face 'reddigg-ui-code))
        ((string-match-p "\\`\\(?: \\{4,\\}\\|\t\\)" line)
         (propertize line 'face 'reddigg-ui-code))
        ((string-match-p "\\`&?>" line) (propertize line 'face 'reddigg-ui-quote))
        ((string-match-p "\\`#+ " line) (propertize line 'face 'reddigg-ui-heading))
        (t (let ((s (copy-sequence line)) (i 0))
             (while (string-match "`[^`\n]+`" s i)
               (add-face-text-property (match-beginning 0) (match-end 0)
                                       'reddigg-ui-code nil s)
               (setq i (match-end 0)))
             s)))
       out))
    (string-join (nreverse out) "\n")))

;;;; post page state

(defvar-local reddigg-ui--post nil "The post hash table of this page.")
(defvar-local reddigg-ui--from nil "The listing buffer this post came from.")
(defvar-local reddigg-ui--index nil "Position of the post in its listing.")
(defvar-local reddigg-ui--restore nil "Window configuration to put back on q.")
(put 'reddigg-ui--restore 'permanent-local t)
(defvar-local reddigg-ui--new-ids nil "Ids collected while rendering, marked seen at the end.")
(defvar-local reddigg-ui--path nil "Reddit permalink this post page shows.")
(defvar-local reddigg-ui--prior nil "Non-nil when the post was seen before this visit.")

;;;; modes and keys
;;
;; n/p step rows (elfeed's letters); t/c stay xah-fly's next/previous
;; line, so text still moves the way it does everywhere else.

(defvar reddigg-ui-mode-map
  (let ((m (make-sparse-keymap)))
    (define-key m "n" #'reddigg-ui-next)
    (define-key m "p" #'reddigg-ui-prev)
    (define-key m "q" #'reddigg-ui-back)
    (define-key m "l" #'reddigg-ui-back)
    (define-key m (kbd "DEL") #'reddigg-ui-back)
    (define-key m (kbd "<delete>") #'reddigg-ui-back)
    (define-key m "g" #'reddigg-ui-reload)
    (define-key m "h" #'reddigg-ui-home)
    (define-key m "v" #'reddigg-ui-play)
    (define-key m "o" #'reddigg-ui-browse)
    (define-key m "w" #'reddigg-ui-copy-link)
    (define-key m "i" #'reddigg-ui-view-post-image)
    (define-key m "?" #'describe-mode)
    m)
  "Keys shared by the reddigg pages.")

(defun reddigg-ui--header (left &optional right)
  "Header line text: LEFT, then RIGHT pinned to the right edge."
  (concat " " (propertize left 'face 'reddigg-ui-header)
          (when right
            (concat (propertize " " 'display '(space :align-to (- right 2)))
                    (propertize right 'face 'reddigg-ui-header-dim)))))

(define-derived-mode reddigg-ui-mode special-mode "reddigg"
  "Base mode of the reddigg pages."
  (setq-local truncate-lines nil
              buffer-undo-list t
              revert-buffer-function (lambda (&rest _) (reddigg-ui-reload)))
  (visual-line-mode 1))

(define-derived-mode reddigg-ui-home-mode reddigg-ui-mode "reddigg-home"
  "Account subscriptions.")
(define-derived-mode reddigg-ui-list-mode reddigg-ui-mode "reddigg-list"
  "A sub's posts.")
(define-derived-mode reddigg-ui-post-mode reddigg-ui-mode "reddigg-post"
  "A post with its comments."
  (goto-address-mode 1))

(define-key reddigg-ui-home-mode-map (kbd "RET") #'reddigg-ui-home-open)
(define-key reddigg-ui-home-mode-map "o" #'reddigg-ui-goto-sub)
(define-key reddigg-ui-list-mode-map (kbd "RET") #'reddigg-ui-list-open)
(define-key reddigg-ui-list-mode-map "s" #'reddigg-ui-sort)
(define-key reddigg-ui-list-mode-map "T" #'reddigg-ui-scope)
(define-key reddigg-ui-list-mode-map ">" #'reddigg-ui-more-posts)
(define-key reddigg-ui-list-mode-map "H" #'reddigg-ui-toggle-hide-seen)
(define-key reddigg-ui-list-mode-map "o" #'reddigg-ui-browse)
(define-key reddigg-ui-post-mode-map (kbd "RET") #'reddigg-ui-post-ret)
(define-key reddigg-ui-post-mode-map (kbd "TAB") #'reddigg-ui-fold)
(define-key reddigg-ui-post-mode-map (kbd "<tab>") #'reddigg-ui-fold)
(define-key reddigg-ui-post-mode-map (kbd "<backtab>") #'reddigg-ui-fold-all)

;;;; navigation

(defun reddigg-ui--item-start ()
  "Start of the nav item containing point (or the one above it)."
  (let ((p (point)))
    (while (and (> p (point-min)) (not (get-text-property p 'reddigg-ui-item-start)))
      (setq p (1- p)))
    p))

(defun reddigg-ui--next-start (from)
  "Start of the first item after FROM, or nil."
  (let ((p from))
    (while (and (setq p (next-single-property-change p 'reddigg-ui-item-start))
                (not (get-text-property p 'reddigg-ui-item-start))))
    p))

(defun reddigg-ui-next ()
  "Next row."
  (interactive)
  (cond ((derived-mode-p 'reddigg-ui-post-mode)
         (reddigg-ui-walk-next))
        (t
         (let ((p (reddigg-ui--next-start (point))))
           (if p (goto-char p) (message "last one"))))))

(defun reddigg-ui-prev ()
  "Previous row."
  (interactive)
  (cond ((derived-mode-p 'reddigg-ui-post-mode)
         (reddigg-ui-walk-prev))
        (t
         (let ((p (1- (reddigg-ui--item-start))))
           (while (and (> p (point-min)) (not (get-text-property p 'reddigg-ui-item-start)))
             (setq p (1- p)))
           (if (get-text-property p 'reddigg-ui-item-start)
               (goto-char p)
             (message "first one"))))))

(defun reddigg-ui--mark-item (beg end &rest props)
  "Make BEG..END a nav item carrying PROPS."
  (add-text-properties beg end (append '(reddigg-ui-nav t) props))
  (put-text-property beg (1+ beg) 'reddigg-ui-item-start t))

(defun reddigg-ui--prop (prop)
  "PROP at point, or at the start of the item containing point."
  (or (get-text-property (point) prop)
      (get-text-property (reddigg-ui--item-start) prop)))

(defun reddigg-ui-back ()
  "Leave the post for its listing, or bury this page."
  (interactive)
  (cond
   ((and (derived-mode-p 'reddigg-ui-post-mode) reddigg-ui--restore)
    (let ((config reddigg-ui--restore))
      (setq reddigg-ui--restore nil)
      (set-window-configuration config)
      (set-buffer (window-buffer (selected-window)))))
   (t (quit-window t))))

;;;; home

(defvar reddigg-ui--home-buffer "*reddigg*")

(defun reddigg-ui--read-cache ()
  "(TIME . SUBS) from the cache file, or nil."
  (let ((f (expand-file-name reddigg-ui-cache-file)))
    (when (file-readable-p f)
      (ignore-errors
        (with-temp-buffer (insert-file-contents f) (read (current-buffer)))))))

(defun reddigg-ui--write-cache (subs)
  (let ((f (expand-file-name reddigg-ui-cache-file)))
    (make-directory (file-name-directory f) t)
    (with-temp-file f (prin1 (cons (float-time) subs) (current-buffer)))))

(defun reddigg-ui--fetch-subs (cb &optional after acc)
  "Page through the account's subscriptions.
Call CB with a list of (NAME SUBSCRIBERS ICON-URL)."
  (reddigg-ui--get
   (concat "/subreddits/mine/subscriber.json?limit=100&raw_json=1"
           (and after (concat "&after=" after)))
   (lambda (res)
     (let* ((data (gethash "data" res))
            (acc (append acc
                         (mapcar (lambda (c)
                                   (let ((d (gethash "data" c)))
                                     (list (gethash "display_name" d)
                                           (gethash "subscribers" d)
                                           (let ((icon (or (gethash "community_icon" d)
                                                           (gethash "icon_img" d))))
                                             (and (stringp icon) (not (string-empty-p icon))
                                                  icon)))))
                                 (reddigg-ui--list (gethash "children" data)))))
            (next (gethash "after" data)))
       (if (and next (< (length acc) 1000))
           (reddigg-ui--fetch-subs cb next acc)
         (funcall cb (sort acc (lambda (a b)
                                 (string< (downcase (car a)) (downcase (car b)))))))))))

(defun reddigg-ui--insert-home-row (name label extra icon)
  "Insert a home row for sub NAME, its LABEL, EXTRA note and ICON url."
  (let ((b (point))
        (cell nil))
    (if icon
        (setq cell (reddigg-ui--insert-cell reddigg-ui-icon-size
                                            reddigg-ui-icon-size 8))
      (insert (propertize " " 'display (list 'space :width (list reddigg-ui-icon-size)
                                             :height (list reddigg-ui-icon-size))
                          'face 'reddigg-ui-icon)
              (reddigg-ui--px 8)))
    (insert (propertize (format "%-26s" label) 'face 'reddigg-ui-sub)
            (propertize (or extra "") 'face 'reddigg-ui-meta)
            "\n")
    (reddigg-ui--mark-item b (point) 'reddigg-ui-sub name)
    (when (and icon cell)
      (reddigg-ui--show-image-in-cell
       cell icon (+ reddigg-ui-icon-size 8)
       :max-width reddigg-ui-icon-size :max-height reddigg-ui-icon-size))))

(defun reddigg-ui--render-home (subs)
  (with-current-buffer (get-buffer-create reddigg-ui--home-buffer)
    (let ((inhibit-read-only t)
          (line (line-number-at-pos))
          (name (get-text-property (point) 'reddigg-ui-sub)))
      (erase-buffer)
      (setq header-line-format
            (reddigg-ui--header (format "reddit · %d subs" (length subs))
                                "RET open · o sub · g refresh · ? keys"))
      (dolist (p reddigg-ui-pinned)
        (reddigg-ui--insert-home-row p (concat "r/" p) "  pinned" nil))
      (reddigg-ui--insert-home-row :front "Frontpage" "  your home feed" nil)
      (insert "\n" (propertize (format "SUBBED %d" (length subs))
                               'face 'reddigg-ui-header-dim) "\n\n")
      (dolist (s subs)
        (reddigg-ui--insert-home-row
         (nth 0 s) (concat "r/" (nth 0 s))
         (if (nth 1 s)
             (format "  %s members" (reddigg-ui--num (nth 1 s)))
           "")
         (nth 2 s)))
      (goto-char (point-min))
      (if-let* ((m (and name (text-property-search-forward 'reddigg-ui-sub name #'equal))))
          (goto-char (prop-match-beginning m))
        (goto-char (point-min))
        (forward-line (max 0 (1- line))))
      (reddigg-ui--snap))))

(defun reddigg-ui--snap ()
  "Move point to the nearest item at or after it."
  (unless (get-text-property (point) 'reddigg-ui-nav)
    (let ((p (reddigg-ui--next-start (point))))
      (when p (goto-char p)))))

;;;###autoload
(defun reddigg-ui-home (&optional force)
  "Open the home page.  With FORCE (prefix), refetch the subscriptions."
  (interactive "P")
  (let ((buf (get-buffer-create reddigg-ui--home-buffer)))
    (with-current-buffer buf
      (unless (derived-mode-p 'reddigg-ui-home-mode) (reddigg-ui-home-mode)))
    (switch-to-buffer buf)
    (let ((cache (reddigg-ui--read-cache)))
      (when cache (reddigg-ui--render-home (cdr cache)))
      (when (or force (not cache)
                (> (- (float-time) (car cache)) reddigg-ui-cache-ttl))
        (message "reddigg: loading subscriptions...")
        (reddigg-ui--fetch-subs
         (lambda (subs)
           (reddigg-ui--write-cache subs)
           (when (buffer-live-p buf) (reddigg-ui--render-home subs))
           (message "reddigg: %d subscriptions" (length subs))))
        (unless cache (reddigg-ui--render-home nil))))))

(defun reddigg-ui-home-open ()
  "Open the sub at point."
  (interactive)
  (let ((s (get-text-property (point) 'reddigg-ui-sub)))
    (if s (reddigg-ui-sub s) (user-error "No sub here"))))

(defun reddigg-ui-goto-sub (sub)
  "Open SUB by name."
  (interactive (list (completing-read
                      "Sub: " (mapcar #'car (cdr (reddigg-ui--read-cache))))))
  (reddigg-ui-sub (string-remove-prefix "r/" sub)))

;;;; listing

(defvar-local reddigg-ui--sub nil "Sub name, or :front.")
(defvar-local reddigg-ui--sort 'hot)
(defvar-local reddigg-ui--scope 'week)
(defvar-local reddigg-ui--after nil)
(defvar-local reddigg-ui--posts nil "Post hash tables loaded so far.")
(defvar-local reddigg-ui--hide-seen nil)

(defun reddigg-ui--list-path (sub sort scope after)
  ;; old.reddit is picky through the bridge: top and controversial work
  ;; as a path segment (`/r/x/top.json'; a `sort=top' query is ignored
  ;; and gives hot), while hot, new and rising as segments answer 403
  ;; and want the bare listing, new/rising with `sort=' in the query.
  (concat (if (eq sub :front) "" (format "/r/%s" sub))
          (if (memq sort '(top controversial)) (format "/%s" sort)
            (if (eq sub :front) "/" ""))
          ".json?raw_json=1&limit=" (number-to-string reddigg-ui-limit)
          (unless (memq sort '(hot top controversial)) (format "&sort=%s" sort))
          (when (memq sort '(top controversial)) (format "&t=%s" scope))
          (when after (concat "&after=" after))))

;;;###autoload
(defun reddigg-ui-sub (sub &optional sort scope)
  "Open the listing of SUB (a name, or :front for the home feed)."
  (interactive (list (string-remove-prefix "r/" (read-string "Sub: "))))
  (let ((buf (get-buffer-create
              (if (eq sub :front) "*reddigg: frontpage*" (format "*reddigg: r/%s*" sub)))))
    (with-current-buffer buf
      (unless (derived-mode-p 'reddigg-ui-list-mode) (reddigg-ui-list-mode))
      (setq reddigg-ui--sub sub
            reddigg-ui--sort (or sort reddigg-ui--sort)
            reddigg-ui--scope (or scope reddigg-ui--scope)))
    (switch-to-buffer buf)
    (unless (with-current-buffer buf reddigg-ui--posts)
      (reddigg-ui--load-posts buf))))

(defun reddigg-ui--load-posts (buf &optional append)
  (with-current-buffer buf
    (let ((after (and append reddigg-ui--after)))
      (message "reddigg: loading...")
      (reddigg-ui--get
       (reddigg-ui--list-path reddigg-ui--sub reddigg-ui--sort reddigg-ui--scope after)
       (lambda (res)
         (when (buffer-live-p buf)
           (with-current-buffer buf
             (let ((data (gethash "data" res)))
               (setq reddigg-ui--after (gethash "after" data)
                     reddigg-ui--posts
                     (append (and append reddigg-ui--posts)
                             (mapcar (lambda (c) (gethash "data" c))
                                     (reddigg-ui--list (gethash "children" data)))))
               (reddigg-ui--render-list)
               (message "reddigg: %d posts" (length reddigg-ui--posts))))))))))

(defun reddigg-ui--media-tag (post)
  (cond ((eq (gethash "is_video" post) t)
         (format "video %s" (reddigg-ui--duration
                             (reddigg-ui--get-in post "secure_media" "reddit_video" "duration"))))
        ((eq (gethash "is_gallery" post) t)
         (format "gallery %d" (length (reddigg--gallery-urls post))))
        ((reddigg-ui--get-in post "preview" "images" 0 "variants" "gif") "gif")
        ((equal (gethash "post_hint" post) "image") "image")))

(defun reddigg-ui--render-list ()
  (let ((inhibit-read-only t)
        (id (let ((p (reddigg-ui--prop 'reddigg-ui-post))) (and p (gethash "id" p))))
        (hidden 0))
    (erase-buffer)
    (dolist (p reddigg-ui--posts)
      (let ((seen (reddigg-ui--seen-p (gethash "id" p))))
        (if (and seen reddigg-ui--hide-seen)
            (cl-incf hidden)
          (reddigg-ui--insert-row p seen))))
    (insert "\n"
            (propertize (if reddigg-ui--after "  > more posts" "  end of listing")
                        'face 'reddigg-ui-media)
            (if (> hidden 0)
                (propertize (format "        %d seen hidden (H)" hidden)
                            'face 'reddigg-ui-header-dim)
              "")
            "\n")
    (setq header-line-format
          (reddigg-ui--header
           (format "%s · %s%s · %d posts"
                   (if (eq reddigg-ui--sub :front) "frontpage" (concat "r/" reddigg-ui--sub))
                   reddigg-ui--sort
                   (if (memq reddigg-ui--sort '(top controversial))
                       (format " %s" reddigg-ui--scope) "")
                   (length reddigg-ui--posts))
           (if reddigg-ui--hide-seen "n/p · RET open · H show seen · ? keys"
             "n/p · RET open · s sort · T scope · ? keys")))
    (goto-char (point-min))
    (if-let* ((m (and id (text-property-search-forward 'reddigg-ui-pid id #'equal))))
        (goto-char (prop-match-beginning m))
      (reddigg-ui--snap))))

(defun reddigg-ui--insert-row (post seen)
  "Insert POST's row; SEEN dims the title."
  (let* ((start (point))
         (spec (reddigg-ui--thumb-spec post))
         (column (reddigg-ui--text-column))
         (cell (reddigg-ui--insert-thumb (car-safe spec)))
         (title-start (point))
         (flair (gethash "link_flair_text" post))
         (media (reddigg-ui--media-tag post)))
    (insert (propertize (gethash "title" post)
                        'face (if seen 'reddigg-ui-seen 'reddigg-ui-title))
            (if (and flair (not (string-empty-p flair)))
                (propertize (format "  [%s]" flair) 'face 'reddigg-ui-meta) "")
            (if (eq (gethash "over_18" post) t) (propertize "  NSFW" 'face 'error) ""))
    (put-text-property title-start (point) 'wrap-prefix (reddigg-ui--px column))
    (put-text-property title-start (point) 'reddigg-ui-title-region t)
    (insert "\n" (reddigg-ui--px column)
            (propertize (format "%s" (reddigg-ui--num (gethash "score" post)))
                        'face 'reddigg-ui-score)
            (propertize " ▲  " 'face 'reddigg-ui-meta)
            (propertize (format "u/%s" (gethash "author" post)) 'face 'reddigg-ui-author)
            (propertize (format "  %s  %s comments"
                                (reddigg-ui--age (gethash "created_utc" post))
                                (reddigg-ui--num (gethash "num_comments" post)))
                        'face 'reddigg-ui-meta)
            (if (eq reddigg-ui--sub :front)
                (concat "  " (propertize (format "r/%s" (gethash "subreddit" post))
                                         'face 'reddigg-ui-sub))
              "")
            (if media
                (concat "  " (propertize (format "[%s]" media) 'face 'reddigg-ui-media))
              "")
            "\n")
    (reddigg-ui--mark-item start (point) 'reddigg-ui-post post
                           'reddigg-ui-pid (gethash "id" post))
    cell))

(defun reddigg-ui--dim-row ()
  "Dim the title of the row at point (the post was just opened)."
  (let ((inhibit-read-only t)
        (b (reddigg-ui--item-start)))
    (save-excursion
      (goto-char b)
      (let ((s (next-single-property-change b 'reddigg-ui-title-region))
            (e (next-single-property-change
                b 'reddigg-ui-title-region nil (line-end-position))))
        (ignore e)
        (when s
          (put-text-property s (or (next-single-property-change
                                    s 'reddigg-ui-title-region nil (line-end-position))
                                   (line-end-position))
                             'face 'reddigg-ui-seen))))))

(defun reddigg-ui--goto-post-row (id)
  "Move point in this listing to the row of post ID, when it is loaded."
  (when id
    (save-excursion
      (goto-char (point-min))
      (when-let* ((m (text-property-search-forward 'reddigg-ui-pid id #'equal)))
        (goto-char (prop-match-beginning m))
        (reddigg-ui--dim-row)
        t))))

(defun reddigg-ui-list-open ()
  "Open the post at point, full frame."
  (interactive)
  (let ((post (reddigg-ui--prop 'reddigg-ui-post)))
    (unless post (user-error "No post here"))
    (reddigg-ui--dim-row)
    (reddigg-ui--open-post post (current-buffer))))

(defun reddigg-ui-more-posts ()
  "Load the next page of posts."
  (interactive)
  (if reddigg-ui--after
      (reddigg-ui--load-posts (current-buffer) t)
    (message "end of listing")))

(defun reddigg-ui-toggle-hide-seen ()
  "Hide or show posts already read."
  (interactive)
  (setq reddigg-ui--hide-seen (not reddigg-ui--hide-seen))
  (reddigg-ui--render-list))

(defun reddigg-ui--read-scope ()
  (intern (completing-read "Scope: " '("hour" "day" "week" "month" "year" "all")
                           nil t nil nil (symbol-name reddigg-ui--scope))))

(defun reddigg-ui-sort (sort)
  "Reload with SORT (asks for the scope of top and controversial)."
  (interactive (list (intern (completing-read "Sort: " '("hot" "new" "top" "rising" "controversial")
                                              nil t nil nil (symbol-name reddigg-ui--sort)))))
  (setq reddigg-ui--sort sort)
  (when (memq sort '(top controversial))
    (setq reddigg-ui--scope (reddigg-ui--read-scope)))
  (setq reddigg-ui--posts nil reddigg-ui--after nil)
  (reddigg-ui--load-posts (current-buffer)))

(defun reddigg-ui-scope (scope)
  "Set the time SCOPE (top and controversial sorts) and reload."
  (interactive (list (reddigg-ui--read-scope)))
  (setq reddigg-ui--scope scope)
  (unless (memq reddigg-ui--sort '(top controversial))
    (setq reddigg-ui--sort 'top))
  (setq reddigg-ui--posts nil reddigg-ui--after nil)
  (reddigg-ui--load-posts (current-buffer)))

;;;; links, media, images

(defun reddigg-ui--image-url-p (url)
  (and (stringp url)
       (string-match-p "\\`https://\\(?:i\\.redd\\.it\\|i\\.imgur\\.com\\|preview\\.redd\\.it\\)/[^ ?]+\\.\\(?:jpe?g\\|png\\|gif\\|webp\\)" url)))

(defun reddigg-ui--post-image-urls (post)
  "Image URLs to show for POST: gallery, direct image, gif, or its preview."
  (when post
    (let* ((url (gethash "url" post))
           (img0 (reddigg-ui--get-in post "preview" "images" 0))
           (gif (and img0 (reddigg-ui--get-in img0 "variants" "gif" "source" "url")))
           (res (and img0 (reddigg-ui--list (gethash "resolutions" img0))))
           (fit (and res (or (car (last (seq-filter
                                         (lambda (r) (<= (or (gethash "width" r) 0)
                                                         reddigg-ui-image-width))
                                         res)))
                             (car res)))))
      (cond ((eq (gethash "is_gallery" post) t) (reddigg--gallery-urls post))
            (gif (list gif))
            ((reddigg-ui--image-url-p url) (list url))
            (fit (list (gethash "url" fit)))
            (img0 (list (reddigg-ui--get-in img0 "source" "url")))))))

(defun reddigg-ui--video-url (post)
  "A URL mpv/yt-dlp can play for POST, or nil.
Reddit's fallback_url is video only, so the HLS stream (with sound) goes first."
  (or (reddigg-ui--get-in post "secure_media" "reddit_video" "hls_url")
      (reddigg-ui--get-in post "media" "reddit_video" "hls_url")
      (reddigg-ui--get-in post "secure_media" "reddit_video" "fallback_url")
      (let ((u (gethash "url" post)))
        (and (not (eq (gethash "is_self" post) t))
             (stringp u)
             (or (equal (gethash "post_hint" post) "rich:video")
                 (string-match-p "youtu\\|streamable\\|v\\.redd\\.it\\|gfycat\\|redgifs\\|vimeo\\|twitch\\|\\.mp4\\'" u))
             u))))

(defun reddigg-ui--mpv (url)
  "Play URL in mpv (yt-dlp resolves it), without taking focus."
  (start-process "reddigg-mpv" nil "mpv" "--wayland-app-id=mpv-pi" url)
  (message "reddigg: playing %s" url))

(defun reddigg-ui--current-post ()
  (cond ((derived-mode-p 'reddigg-ui-post-mode) reddigg-ui--post)
        (t (reddigg-ui--prop 'reddigg-ui-post))))

(defun reddigg-ui-play ()
  "Play the video of this post."
  (interactive)
  (let* ((p (or (reddigg-ui--current-post) (user-error "No post here")))
         (u (or (reddigg-ui--video-url p) (user-error "No video in this post"))))
    (funcall reddigg-ui-player-function u)))

(defun reddigg-ui-browse ()
  "Open the post in the browser (its link, or its reddit page)."
  (interactive)
  (let* ((p (or (reddigg-ui--current-post) (user-error "No post here")))
         (u (gethash "url" p)))
    (browse-url (if (or (eq (gethash "is_self" p) t) (not (stringp u)))
                    (concat "https://old.reddit.com" (gethash "permalink" p))
                  u))))

(defun reddigg-ui-copy-link ()
  "Copy the reddit link of this post."
  (interactive)
  (let* ((p (or (reddigg-ui--current-post) (user-error "No post here")))
         (u (concat "https://www.reddit.com" (gethash "permalink" p))))
    (kill-new u)
    (message "%s" u)))

(defun reddigg-ui-view-post-image ()
  "Show this post's image."
  (interactive)
  (let* ((p (or (reddigg-ui--current-post) (user-error "No post here")))
         (urls (reddigg-ui--post-image-urls p)))
    (if (not urls) (user-error "No image in this post")
      (reddigg-ui--image-wide (car urls)))))

(defun reddigg-ui--image-wide (url)
  "Show URL at its natural size in its own buffer."
  (reddigg-ui--fetch-image
   url
   (lambda (img)
     (if (not img) (message "reddigg: could not load %s" url)
       (with-current-buffer (get-buffer-create "*reddigg image*")
         (special-mode)
         (let ((inhibit-read-only t))
           (erase-buffer)
           (insert-image img)
           (insert "\n" (propertize url 'face 'reddigg-ui-meta) "\n"))
         (goto-char (point-min))
         (switch-to-buffer (current-buffer)))))
   :max-width 1600))

;;;; post page
;;
;; One buffer, reused: it knows the listing it came from and where in it
;; the post is, so n/p walk the listing without going back, and q puts
;; the frame back the way it was.

(defvar reddigg-ui--post-buffer "*reddigg: post*")

;;;###autoload
(defun reddigg-ui-post (path &optional post-from)
  "Open the post at reddit PATH (a permalink or URL).
POST-FROM, when given, is the listing to walk with n/p."
  (interactive (list (read-string "Post URL or path: ")))
  (let ((path (concat "/" (reddigg--normalize-cmt-path path) "/")))
    (reddigg-ui--show-post path post-from nil)))

(defun reddigg-ui--open-post (post listing)
  "Open POST from LISTING, full frame, and remember where it sits."
  (let ((index (and listing
                    (with-current-buffer listing
                      (seq-position reddigg-ui--posts post
                                    (lambda (a b) (equal (gethash "id" a)
                                                         (gethash "id" b))))))))
    (reddigg-ui--show-post (concat "/" (reddigg--normalize-cmt-path
                                        (gethash "permalink" post)) "/")
                           listing index)))

(defun reddigg-ui--show-post (path listing index)
  "Show the post at PATH; LISTING and INDEX let n/p walk it."
  (let* ((buf (get-buffer-create reddigg-ui--post-buffer))
         (config (or (and (eq (window-buffer) buf)
                          (buffer-local-value 'reddigg-ui--restore buf))
                     (current-window-configuration))))
    (with-current-buffer buf
      (unless (derived-mode-p 'reddigg-ui-post-mode) (reddigg-ui-post-mode))
      (setq reddigg-ui--from listing
            reddigg-ui--index index
            reddigg-ui--path path)
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (propertize "loading..." 'face 'reddigg-ui-meta))))
    (switch-to-buffer buf)
    (delete-other-windows)
    (with-current-buffer buf (setq reddigg-ui--restore config))
    (reddigg-ui--load-post buf)))

(defun reddigg-ui-walk-next () (interactive) (reddigg-ui--walk 1))
(defun reddigg-ui-walk-prev () (interactive) (reddigg-ui--walk -1))

(defun reddigg-ui--walk (dir)
  "Open the next (DIR 1) or previous post of the listing."
  (if (not (and reddigg-ui--from (buffer-live-p reddigg-ui--from) reddigg-ui--index))
      (message "no listing to walk here (%s)"
               (if dir "n" "p"))
    (let* ((posts (buffer-local-value 'reddigg-ui--posts reddigg-ui--from))
           (i (+ reddigg-ui--index dir)))
      (if (or (< i 0) (>= i (length posts)))
          (message (if dir "last post" "first post"))
        (let ((post (nth i posts)))
          ;; The listing follows along: its point sits on the row we read.
          (with-current-buffer reddigg-ui--from
            (reddigg-ui--goto-post-row (gethash "id" post)))
          (reddigg-ui--show-post
           (concat "/" (reddigg--normalize-cmt-path (gethash "permalink" post)) "/")
           reddigg-ui--from i))))))

(defun reddigg-ui--load-post (buf)
  (with-current-buffer buf
    (reddigg-ui--get
     (concat (string-remove-suffix "/" reddigg-ui--path) ".json?raw_json=1&limit=500")
     (lambda (res)
       (when (buffer-live-p buf)
         (with-current-buffer buf (reddigg-ui--render-post res))))
     (lambda (m) (message "reddigg: %s" m)))))

(defun reddigg-ui--bar (depth)
  "Line prefix for DEPTH."
  (let ((faces '(reddigg-ui-bar-1 reddigg-ui-bar-2 reddigg-ui-bar-3 reddigg-ui-bar-4))
        (s ""))
    (dotimes (i depth)
      (setq s (concat s (propertize "│ " 'face (nth (% i 4) faces)))))
    s))

(defun reddigg-ui--post-header (post)
  "Header line for POST, with the walk position when there is one."
  (reddigg-ui--header
   (format "%s · %s pts · %s comments%s"
           (propertize (format "r/%s" (gethash "subreddit" post)) 'face 'reddigg-ui-sub)
           (reddigg-ui--num (gethash "score" post))
           (reddigg-ui--num (gethash "num_comments" post))
           (if (and reddigg-ui--from reddigg-ui--index)
               (format " · post %d/%d" (1+ reddigg-ui--index)
                       (length (buffer-local-value 'reddigg-ui--posts reddigg-ui--from)))
             ""))
   "n/p posts · TAB fold · v play · q back"))

(defun reddigg-ui--render-post (res)
  (let* ((post (gethash "data" (reddigg-ui--get-in res 0 "data" "children" 0)))
         (pid (gethash "id" post))
         (inhibit-read-only t))
    (setq reddigg-ui--post post
          reddigg-ui--prior (reddigg-ui--seen-p pid)
          reddigg-ui--new-ids (list pid)
          header-line-format (reddigg-ui--post-header post))
    (erase-buffer)
    (insert (propertize (gethash "title" post)
                        'face '(:inherit reddigg-ui-title :height 1.25)) "\n")
    (insert (propertize (format "u/%s" (gethash "author" post)) 'face 'reddigg-ui-author)
            (propertize (format "  %s pts  %s  %s comments"
                                (reddigg-ui--num (gethash "score" post))
                                (reddigg-ui--age (gethash "created_utc" post))
                                (reddigg-ui--num (gethash "num_comments" post)))
                        'face 'reddigg-ui-meta)
            (let ((flair (gethash "link_flair_text" post)))
              (if (and flair (not (string-empty-p flair)))
                  (propertize (format "  [%s]" flair) 'face 'reddigg-ui-meta) ""))
            "\n")
    (let ((u (gethash "url" post)))
      (unless (or (eq (gethash "is_self" post) t) (reddigg-ui--image-url-p u))
        (insert (propertize u 'face 'link) "\n")))
    (let ((tag (reddigg-ui--media-tag post)))
      (when (and tag (reddigg-ui--video-url post))
        (insert (propertize (format "  [%s]  v to play" tag) 'face 'reddigg-ui-media) "\n")))
    (dolist (url (reddigg-ui--post-image-urls post))
      (let ((cell (reddigg-ui--insert-cell 1 1 0)))
        (ignore cell)
        (reddigg-ui--show-image-in-cell cell url 1 :max-width reddigg-ui-image-width)))
    (let ((text (gethash "selftext" post)))
      (when (and (stringp text) (not (string-empty-p text)))
        (insert "\n" (reddigg-ui--format-body text) "\n")))
    (insert (propertize (format "COMMENTS %s\n" (reddigg-ui--num (gethash "num_comments" post)))
                        'face 'reddigg-ui-header-dim))
    (let ((cmts (reddigg-ui--get-in res 1 "data" "children")))
      (reddigg-ui--insert-comments (reddigg-ui--list cmts) 0))
    (reddigg-ui--mark-seen reddigg-ui--new-ids)
    (goto-char (point-min))
    (message "")))

(defun reddigg-ui--insert-comments (things depth)
  "Insert THINGS (comment/more hash tables) at point, at DEPTH."
  (dolist (th things)
    (let ((kind (gethash "kind" th))
          (data (gethash "data" th)))
      (cond
       ((equal kind "more")
        (reddigg-ui--insert-more data depth))
       ((hash-table-p data)
        (reddigg-ui--insert-comment data depth)
        (let ((replies (gethash "replies" data)))
          (when (hash-table-p replies)
            (reddigg-ui--insert-comments
             (reddigg-ui--list (reddigg-ui--get-in replies "data" "children"))
             (1+ depth)))))))))

(defun reddigg-ui--insert-comment (data depth)
  (let* ((id (gethash "id" data))
         (seen (reddigg-ui--seen-p id))
         (new (and reddigg-ui--prior (not seen)))
         (prefix (reddigg-ui--bar depth))
         (b (point))
         (score (gethash "score" data))
         (mine (equal (gethash "author" data) (gethash "author" reddigg-ui--post))))
    (push id reddigg-ui--new-ids)
    (insert (if new (propertize "● " 'face 'reddigg-ui-new) "")
            (propertize (format "u/%s" (or (gethash "author" data) "[deleted]"))
                        'face (if mine
                                  '(:inherit reddigg-ui-author :weight bold)
                                'reddigg-ui-author))
            (propertize (format "  %s  %s"
                                (if (numberp score)
                                    (format "%s pts" (reddigg-ui--num score))
                                  "[score hidden]")
                                (reddigg-ui--age (gethash "created_utc" data)))
                        'face 'reddigg-ui-meta))
    (add-text-properties b (point) (list 'line-prefix prefix 'wrap-prefix prefix))
    (reddigg-ui--mark-item b (point) 'reddigg-ui-cid id 'reddigg-ui-depth depth
                           'reddigg-ui-cdata data)
    (let ((bb (point)))
      (insert "\n" (reddigg-ui--format-body (or (gethash "body" data) "")) "\n")
      (add-text-properties (1+ bb) (point) (list 'line-prefix prefix 'wrap-prefix prefix))
      (when (and seen (not new))
        (add-face-text-property b (point) 'reddigg-ui-seen t)))))

(defun reddigg-ui--insert-more (data depth)
  (let* ((ids (reddigg-ui--list (gethash "children" data)))
         (prefix (reddigg-ui--bar depth))
         (b (point))
         (count (or (gethash "count" data) (length ids))))
    (insert (propertize (if ids (format "[+%d more replies]" count) "[continue this thread]")
                        'face 'reddigg-ui-media))
    (add-text-properties b (point) (list 'line-prefix prefix 'wrap-prefix prefix))
    (reddigg-ui--mark-item b (point) 'reddigg-ui-depth depth
                           'reddigg-ui-more (or ids t)
                           'reddigg-ui-parent (gethash "parent_id" data))
    (insert "\n")))

;;;; folding

(defun reddigg-ui--cmt-header ()
  "Start of the comment header at or above point, or nil."
  (save-excursion
    (beginning-of-line)
    (while (and (not (bobp)) (not (get-text-property (point) 'reddigg-ui-cid)))
      (forward-line -1))
    (and (get-text-property (point) 'reddigg-ui-cid) (point))))

(defun reddigg-ui--subtree-end (start depth)
  "End of the comments below START above DEPTH, and how many."
  (let ((pos (line-end-position)) (n 0) (end nil))
    (save-excursion
      (goto-char start)
      (while (and (not end)
                  (setq pos (next-single-property-change pos 'reddigg-ui-depth nil (point-max))))
        (let ((d (get-text-property pos 'reddigg-ui-depth)))
          (cond ((>= pos (point-max)) (setq end (point-max)))
                ((and d (<= d depth)) (setq end pos))
                (d (cl-incf n)))))
      (cons (or end (point-max)) n))))

(defun reddigg-ui--fold-overlay (eol)
  (seq-find (lambda (o) (overlay-get o 'reddigg-ui-fold)) (overlays-in eol (1+ eol))))

(defun reddigg-ui--fold-at (hdr)
  "Toggle the fold of the comment whose header starts at HDR."
  (save-excursion
    (goto-char hdr)
    (let* ((eol (line-end-position))
           (ov (reddigg-ui--fold-overlay eol)))
      (if ov (delete-overlay ov)
        (let* ((depth (get-text-property hdr 'reddigg-ui-depth))
               (r (reddigg-ui--subtree-end hdr depth))
               (end (1- (car r))))
          (when (> end eol)
            (let ((o (make-overlay eol end)))
              (overlay-put o 'reddigg-ui-fold t)
              (overlay-put o 'display
                           (propertize (if (> (cdr r) 0)
                                           (format " [+%d replies]" (cdr r))
                                         " [...]")
                                       'face 'reddigg-ui-media))
              (overlay-put o 'evaporate t))))))))

(defun reddigg-ui-fold ()
  "Fold or unfold the comment at point and its replies."
  (interactive)
  (let ((hdr (reddigg-ui--cmt-header)))
    (if hdr
        (progn (reddigg-ui--fold-at hdr) (goto-char hdr))
      (user-error "Not on a comment"))))

(defun reddigg-ui-fold-all ()
  "Unfold everything, or fold every top-level comment."
  (interactive)
  (let ((ovs (seq-filter (lambda (o) (overlay-get o 'reddigg-ui-fold))
                         (overlays-in (point-min) (point-max)))))
    (if ovs (mapc #'delete-overlay ovs)
      (save-excursion
        (goto-char (point-min))
        (let (p)
          (while (setq p (reddigg-ui--next-start (point)))
            (goto-char p)
            (when (and (get-text-property p 'reddigg-ui-cid)
                       (eql (get-text-property p 'reddigg-ui-depth) 0))
              (reddigg-ui--fold-at p))
            (goto-char (min (point-max) (1+ (line-end-position))))))))))

;;;; RET in a post

(defun reddigg-ui-post-ret ()
  "Follow a link at point, load more replies on a stub, else toggle the fold."
  (interactive)
  (let ((url (thing-at-point 'url t))
        (more (get-text-property (point) 'reddigg-ui-more)))
    (cond (more (reddigg-ui--load-more))
          (url (if (reddigg-ui--image-url-p url)
                   (reddigg-ui--image-wide url)
                 (browse-url url)))
          ((reddigg-ui--cmt-header) (reddigg-ui-fold))
          (t (user-error "Nothing here")))))

(defun reddigg-ui--load-more ()
  (let* ((more (get-text-property (point) 'reddigg-ui-more))
         (depth (get-text-property (point) 'reddigg-ui-depth))
         (parent (get-text-property (point) 'reddigg-ui-parent))
         (buf (current-buffer))
         (start (reddigg-ui--item-start)))
    (if (eq more t)
        ;; "continue this thread": that comment as its own page
        (let ((cid (string-remove-prefix "t1_" parent)))
          (reddigg-ui--show-post (format "%s%s/" reddigg-ui--path cid)
                                 reddigg-ui--from reddigg-ui--index))
      (let* ((batch (seq-take more 100))
             (rest (seq-drop more 100))
             (path (concat (format reddigg--cmt-more-path
                                   (gethash "name" reddigg-ui--post)
                                   (string-join batch ","))
                           "&raw_json=1")))
        (message "reddigg: loading replies...")
        (reddigg-ui--get
         path
         (lambda (res)
           (when (buffer-live-p buf)
             (with-current-buffer buf
               (let* ((things (reddigg--nest-things
                               (mapcar #'reddigg--normalize-thing
                                       (reddigg-ui--list
                                        (reddigg-ui--get-in res "json" "data" "things")))))
                      (inhibit-read-only t)
                      (end (save-excursion (goto-char start) (forward-line 1) (point))))
                 (setq reddigg-ui--new-ids nil)
                 (goto-char start)
                 (delete-region start end)
                 (save-excursion
                   (reddigg-ui--insert-comments things depth)
                   (when rest
                     (let ((h (make-hash-table :test 'equal)))
                       (puthash "children" (vconcat rest) h)
                       (puthash "count" (length rest) h)
                       (reddigg-ui--insert-more h depth))))
                 (reddigg-ui--mark-seen reddigg-ui--new-ids)
                 (message "reddigg: %d replies" (length things))))))
         (lambda (m) (message "reddigg: could not load replies: %s" m)))))))

;;;; reload / entry

(defun reddigg-ui-reload ()
  "Reload this page."
  (interactive)
  (cond ((derived-mode-p 'reddigg-ui-home-mode) (reddigg-ui-home t))
        ((derived-mode-p 'reddigg-ui-list-mode)
         (setq reddigg-ui--posts nil reddigg-ui--after nil)
         (reddigg-ui--load-posts (current-buffer)))
        ((derived-mode-p 'reddigg-ui-post-mode)
         (reddigg-ui--load-post (current-buffer)))))

;;;###autoload
(defalias 'reddigg-ui 'reddigg-ui-home)

(provide 'reddigg-ui)
;;; reddigg-ui.el ends here
