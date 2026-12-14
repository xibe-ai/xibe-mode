;;; xibe-install.el --- Fetch + manage xibe-mode's own xibe binary  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;; xibe-mode is self-contained: rather than depend on the user having `xibe' on
;; PATH, it downloads and manages its OWN pinned xibe binary under
;; `xibe-install-dir'.  The binary is fetched from xibe's GitHub
;; releases (the same per-platform assets that back the ACP registry), verified
;; against the release SHA256SUMS, and made executable.
;;
;; xibe was formerly named agentty.  Releases published before the rename
;; carry `agentty-*' asset names, so the installer falls back to those, and a
;; binary already managed by the old agentty-mode (under
;; ~/.emacs.d/agentty/bin/) is still picked up.
;;
;; Everything here is standard Emacs (`url', `secure-hash') -- no shell tools,
;; no external Elisp deps.

;;; Code:

(require 'url)
(require 'cl-lib)

(defcustom xibe-version "0.3.0"
  "Pinned xibe version xibe-mode installs.  A reproducible default; bump
to upgrade (or use \\[xibe-update])."
  :type 'string :group 'xibe)

(defcustom xibe-repo "xibe-ai/xibe"
  "GitHub owner/repo xibe releases come from."
  :type 'string :group 'xibe)

(defcustom xibe-install-dir
  (expand-file-name "xibe/bin" user-emacs-directory)
  "Directory holding xibe-mode's managed xibe binary."
  :type 'directory :group 'xibe)

(defcustom xibe-verify t
  "When non-nil, verify the downloaded binary against the release SHA256SUMS."
  :type 'boolean :group 'xibe)

;;;; platform -----------------------------------------------------------------

(defun xibe-install--arch ()
  "Normalized CPU arch string: \"aarch64\" or \"x86_64\"."
  (let ((cfg (downcase system-configuration)))
    (cond
     ((string-match-p "\\(aarch64\\|arm64\\)" cfg) "aarch64")
     ((string-match-p "\\(x86_64\\|amd64\\)" cfg) "x86_64")
     (t "x86_64"))))                    ; sane default

(defconst xibe-install--legacy-dir
  (expand-file-name "agentty/bin" user-emacs-directory)
  "Where the old agentty-mode kept its managed binary.")

(defun xibe-install--asset-name (&optional prefix)
  "The xibe release asset name for THIS platform.
Mirrors src/util/update.cpp::platform_asset() in xibe.  PREFIX is the
asset basename (default \"xibe\"; releases before the rename use
\"agentty\")."
  (let ((arch (xibe-install--arch))
        (p (or prefix "xibe")))
    (pcase system-type
      ('gnu/linux
       (concat p (if (equal arch "aarch64") "-linux-aarch64" "-linux-x86_64")))
      ('darwin
       (concat p (if (equal arch "aarch64") "-macos-arm64" "-macos-x86_64")))
      ((or 'windows-nt 'cygwin) (concat p "-windows-x86_64.exe"))
      (_ (error "xibe: unsupported platform %s/%s" system-type arch)))))

(defun xibe-install--binary-path ()
  "Absolute path of the managed binary for the pinned version."
  (expand-file-name
   (format "xibe-%s-%s" xibe-version (xibe-install--asset-name))
   xibe-install-dir))

(defun xibe-install--legacy-binary-path ()
  "Path where the old agentty-mode stored the pinned binary."
  (expand-file-name
   (format "agentty-%s-%s" xibe-version (xibe-install--asset-name "agentty"))
   xibe-install--legacy-dir))

(defun xibe-install--release-url (asset)
  "GitHub release download URL for ASSET at the pinned version."
  (format "https://github.com/%s/releases/download/v%s/%s"
          xibe-repo xibe-version asset))

;;;; download + verify --------------------------------------------------------

(defun xibe-install--fetch (url dest)
  "Download URL to DEST (following redirects).  Signals on HTTP error."
  (let ((buf (url-retrieve-synchronously url t t 60)))
    (unless buf (error "xibe: no response from %s" url))
    (unwind-protect
        (with-current-buffer buf
          (goto-char (point-min))
          ;; status line: "HTTP/1.1 200 OK" (url already followed 3xx)
          (unless (re-search-forward "\\`HTTP/[0-9.]+ 2" nil t)
            (goto-char (point-min))
            (let ((line (buffer-substring (point) (line-end-position))))
              (error "xibe: download failed: %s" line)))
          ;; body starts after the blank line
          (re-search-forward "\r?\n\r?\n" nil t)
          (let ((coding-system-for-write 'binary))
            (write-region (point) (point-max) dest nil 'silent)))
      (kill-buffer buf))))

(defun xibe-install--expected-sha (asset)
  "Fetch the release SHA256SUMS and return the hex digest for ASSET, or nil."
  (let ((buf (ignore-errors
               (url-retrieve-synchronously
                (xibe-install--release-url "SHA256SUMS") t t 30))))
    (when buf
      (unwind-protect
          (with-current-buffer buf
            (goto-char (point-min))
            (when (re-search-forward
                   (format "^\\([0-9a-fA-F]\\{64\\}\\)[ *]+%s$"
                           (regexp-quote asset))
                   nil t)
              (downcase (match-string 1))))
        (kill-buffer buf)))))

(defun xibe-install--sha256 (file)
  "Lowercase hex SHA-256 of FILE."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (let ((coding-system-for-read 'binary))
      (insert-file-contents-literally file))
    (secure-hash 'sha256 (current-buffer))))

;;;; public -------------------------------------------------------------------

;;;###autoload
(defun xibe-installed-p ()
  "Non-nil when the pinned xibe binary is present + executable.
Returns its path.  Falls back to a binary installed by the old
agentty-mode for the same pinned version."
  (cl-some (lambda (p) (and (file-exists-p p) (file-executable-p p) p))
           (list (xibe-install--binary-path)
                 (xibe-install--legacy-binary-path))))

(defun xibe-install--pick-asset ()
  "Return (ASSET . SHA) for the pinned release, preferring `xibe-*' assets.
SHA is nil when the release has no SHA256SUMS entry for either name, in
which case ASSET is the `xibe-*' name."
  (let ((assets (list (xibe-install--asset-name)
                      (xibe-install--asset-name "agentty"))))
    (or (cl-some (lambda (a)
                   (let ((sha (xibe-install--expected-sha a)))
                     (and sha (cons a sha))))
                 assets)
        (cons (car assets) nil))))

;;;###autoload
(defun xibe-install-binary (&optional force)
  "Download + verify the pinned xibe binary.  With FORCE, re-download.
Returns the binary path."
  (interactive "P")
  (let ((dest (xibe-install--binary-path)))
    (if (and (not force) (xibe-installed-p))
        (progn
          (message "xibe: xibe %s already installed at %s"
                   xibe-version (xibe-installed-p))
          (xibe-installed-p))
      (make-directory xibe-install-dir t)
      (let* ((pick (xibe-install--pick-asset))
             (asset (car pick))
             (want (cdr pick))
             (tmp (concat dest ".part")))
        (message "xibe: downloading xibe %s (%s)…" xibe-version asset)
        (xibe-install--fetch (xibe-install--release-url asset) tmp)
        (when xibe-verify
          (let ((got (xibe-install--sha256 tmp)))
            (unless want
              (delete-file tmp)
              (error "xibe: no SHA256SUMS entry for %s; refusing to install \
 unverified binary (set `xibe-verify' to nil to override)" asset))
            (unless (equal want got)
              (delete-file tmp)
              (error "xibe: checksum mismatch for %s (want %s, got %s)"
                     asset want got))))
        (rename-file tmp dest t)
        (unless (memq system-type '(windows-nt cygwin))
          (set-file-modes dest #o755))
        (message "xibe: installed xibe %s → %s" xibe-version dest)
        dest))))

;;;###autoload
(defun xibe-update ()
  "Re-download the pinned xibe (after bumping `xibe-version')."
  (interactive)
  (xibe-install-binary t))

;;;###autoload
(defun xibe-which ()
  "Report which xibe binary xibe-mode will run."
  (interactive)
  (message "xibe binary: %s"
           (or (xibe-installed-p)
               (executable-find "xibe")
               (executable-find "agentty")
               "none installed (M-x xibe-install-binary)")))

(provide 'xibe-install)
;;; xibe-install.el ends here
