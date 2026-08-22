;;; agentty-install.el --- Fetch + manage agentty's own agentty binary  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:
;; agentty is self-contained: rather than depend on the user having `agentty' on
;; PATH, it downloads and manages its OWN pinned agentty binary under
;; `agentty-install-dir'.  The binary is fetched from agentty's GitHub
;; releases (the same per-platform assets that back the ACP registry), verified
;; against the release SHA256SUMS, and made executable.
;;
;; Everything here is standard Emacs (`url', `secure-hash') -- no shell tools,
;; no external Elisp deps.

;;; Code:

(require 'url)
(require 'cl-lib)

(defcustom agentty-version "0.3.0"
  "Pinned agentty version agentty installs.  A reproducible default; bump to
upgrade (or use \\[agentty-update])."
  :type 'string :group 'agentty)

(defcustom agentty-repo "1ay1/agentty"
  "GitHub owner/repo agentty releases come from."
  :type 'string :group 'agentty)

(defcustom agentty-install-dir
  (expand-file-name "agentty/bin" user-emacs-directory)
  "Directory holding agentty's managed agentty binary."
  :type 'directory :group 'agentty)

(defcustom agentty-verify t
  "When non-nil, verify the downloaded binary against the release SHA256SUMS."
  :type 'boolean :group 'agentty)

;;;; platform -----------------------------------------------------------------

(defun agentty-install--arch ()
  "Normalized CPU arch string: \"aarch64\" or \"x86_64\"."
  (let ((cfg (downcase system-configuration)))
    (cond
     ((string-match-p "\\(aarch64\\|arm64\\)" cfg) "aarch64")
     ((string-match-p "\\(x86_64\\|amd64\\)" cfg) "x86_64")
     (t "x86_64"))))                    ; sane default

(defun agentty-install--asset-name ()
  "The agentty release asset name for THIS platform.
Mirrors src/util/update.cpp::platform_asset() in agentty."
  (let ((arch (agentty-install--arch)))
    (pcase system-type
      ('gnu/linux
       (if (equal arch "aarch64") "agentty-linux-aarch64" "agentty-linux-x86_64"))
      ('darwin
       (if (equal arch "aarch64") "agentty-macos-arm64" "agentty-macos-x86_64"))
      ((or 'windows-nt 'cygwin) "agentty-windows-x86_64.exe")
      (_ (error "agentty: unsupported platform %s/%s" system-type arch)))))

(defun agentty-install--binary-path ()
  "Absolute path of the managed binary for the pinned version."
  (expand-file-name
   (format "agentty-%s-%s" agentty-version (agentty-install--asset-name))
   agentty-install-dir))

(defun agentty-install--release-url (asset)
  "GitHub release download URL for ASSET at the pinned version."
  (format "https://github.com/%s/releases/download/v%s/%s"
          agentty-repo agentty-version asset))

;;;; download + verify --------------------------------------------------------

(defun agentty-install--fetch (url dest)
  "Download URL to DEST (following redirects).  Signals on HTTP error."
  (let ((buf (url-retrieve-synchronously url t t 60)))
    (unless buf (error "agentty: no response from %s" url))
    (unwind-protect
        (with-current-buffer buf
          (goto-char (point-min))
          ;; status line: "HTTP/1.1 200 OK" (url already followed 3xx)
          (unless (re-search-forward "\\`HTTP/[0-9.]+ 2" nil t)
            (goto-char (point-min))
            (let ((line (buffer-substring (point) (line-end-position))))
              (error "agentty: download failed: %s" line)))
          ;; body starts after the blank line
          (re-search-forward "\r?\n\r?\n" nil t)
          (let ((coding-system-for-write 'binary))
            (write-region (point) (point-max) dest nil 'silent)))
      (kill-buffer buf))))

(defun agentty-install--expected-sha (asset)
  "Fetch the release SHA256SUMS and return the hex digest for ASSET, or nil."
  (let ((buf (ignore-errors
               (url-retrieve-synchronously
                (agentty-install--release-url "SHA256SUMS") t t 30))))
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

(defun agentty-install--sha256 (file)
  "Lowercase hex SHA-256 of FILE."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (let ((coding-system-for-read 'binary))
      (insert-file-contents-literally file))
    (secure-hash 'sha256 (current-buffer))))

;;;; public -------------------------------------------------------------------

;;;###autoload
(defun agentty-installed-p ()
  "Non-nil when the pinned agentty binary is present + executable."
  (let ((p (agentty-install--binary-path)))
    (and (file-exists-p p) (file-executable-p p) p)))

;;;###autoload
(defun agentty-install-agentty (&optional force)
  "Download + verify agentty's pinned agentty binary.  With FORCE, re-download.
Returns the binary path."
  (interactive "P")
  (let* ((asset (agentty-install--asset-name))
         (dest  (agentty-install--binary-path)))
    (if (and (not force) (agentty-installed-p))
        (progn
          (message "agentty: agentty %s already installed at %s"
                   agentty-version dest)
          dest)
      (make-directory agentty-install-dir t)
      (let ((tmp (concat dest ".part")))
        (message "agentty: downloading agentty %s (%s)…" agentty-version asset)
        (agentty-install--fetch (agentty-install--release-url asset) tmp)
        (when agentty-verify
          (let ((want (agentty-install--expected-sha asset))
                (got  (agentty-install--sha256 tmp)))
            (unless want
              (delete-file tmp)
              (error "agentty: no SHA256SUMS entry for %s; refusing to install \
 unverified binary (set `agentty-verify' to nil to override)" asset))
            (unless (equal want got)
              (delete-file tmp)
              (error "agentty: checksum mismatch for %s (want %s, got %s)"
                     asset want got))))
        (rename-file tmp dest t)
        (unless (memq system-type '(windows-nt cygwin))
          (set-file-modes dest #o755))
        (message "agentty: installed agentty %s → %s" agentty-version dest)
        dest))))

;;;###autoload
(defun agentty-update ()
  "Re-download the pinned agentty (after bumping `agentty-version')."
  (interactive)
  (agentty-install-agentty t))

;;;###autoload
(defun agentty-which ()
  "Report which agentty agentty will run."
  (interactive)
  (message "agentty agentty: %s"
           (or (agentty-installed-p)
               (executable-find "agentty")
               "none installed (M-x agentty-install-agentty)")))

(provide 'agentty-install)
;;; agentty-install.el ends here
