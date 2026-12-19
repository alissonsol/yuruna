// LICENSEURI https://yuruna.link/license
// Copyright (c) 2019-2026 by Alisson Sol et al.
// GUID: 426a76d3-7ed1-4054-a81c-8f3df0fe39bf

package httpsrv

import (
	"download-agent-service/internal/catalog"
	"net/http"
	"yuruna.com/framework/runner/extension/extension-sdk/i18n"
	"yuruna.com/framework/runner/extension/extension-sdk/webui"
)

func prepareLocalizedPages(language string, allowPseudo bool) *webui.Pages {
	// The non-default tables are the embedded web/assets files, the one copy
	// of them this binary carries.
	browser, err := webui.AssetCatalogs(webFS, "web/assets", "download", catalog.Catalogs)
	if err != nil {
		panic("invalid embedded browser catalog: " + err.Error())
	}
	pages, err := webui.NewPages(catalog.Catalogs, browser, catalog.BrowserKernel, language, allowPseudo)
	if err != nil {
		panic("invalid embedded browser catalog: " + err.Error())
	}
	for _, name := range []string{"index.html", "diagnostics.html"} {
		body, err := webFS.ReadFile("web/" + name)
		if err != nil {
			panic("missing embedded page: " + name)
		}
		pages.Prepare(name, body, false)
	}
	return pages
}

// writeLocalizedError keeps the existing error/reason contract and adds a stable
// code so new clients can consume state independently of the selected language.
func (s *Server) writeLocalizedError(w http.ResponseWriter, r *http.Request, status int, code, reason string, args map[string]any) {
	locale := s.pages.Negotiator.Resolve(r)
	i18n.Apply(w.Header(), locale)
	body := map[string]any{"ok": false, "code": code, "error": s.pages.Catalog.Render(code, args, locale.ResolvedTag)}
	if reason != "" {
		body["reason"] = reason
	}
	writeJSON(w, status, body)
}

func (s *Server) writeLocalizedHTTPError(w http.ResponseWriter, r *http.Request, code string, status int) {
	locale := s.pages.Negotiator.Resolve(r)
	i18n.Apply(w.Header(), locale)
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Yuruna-Message-Code", code)
	http.Error(w, s.pages.Catalog.Render(code, nil, locale.ResolvedTag), status)
}
