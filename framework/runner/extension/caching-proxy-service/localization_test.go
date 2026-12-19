// LICENSEURI https://yuruna.link/license
// Copyright (c) 2019-2026 by Alisson Sol et al.
// GUID: 42f57d75-5eb0-4a69-b4d1-b94e7d147a29

package main

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"unicode"

	"yuruna.com/framework/runner/extension/caching-proxy-service/internal/catalog"
	"yuruna.com/framework/runner/extension/extension-sdk/i18n"
)

func TestGeneratedPageLocaleHeadersAndConditionalCache(t *testing.T) {
	prior := localizedPages()
	defer func() { localizedPageStore = prior }()
	for locale := range catalog.Catalogs {
		pages, err := i18n.NewPages(catalog.Catalogs, catalog.BrowserCatalogs, catalog.BrowserKernel, "auto", true)
		if err != nil {
			t.Fatal(err)
		}
		pages.Prepare("index.html", []byte(indexPage), true)
		localizedPageStore = pages
		localizedPageOnce = sync.Once{}
		localizedPageOnce.Do(func() {})
		get := func(language, etag string) *httptest.ResponseRecorder {
			r := httptest.NewRequest(http.MethodGet, "/", nil)
			r.Header.Set("Accept-Language", language)
			r.Header.Set("If-None-Match", etag)
			w := httptest.NewRecorder()
			handleIndex(w, r)
			return w
		}
		english := get("en-US", "")
		w := get(locale, "")
		if w.Code != http.StatusOK || w.Header().Get("Content-Language") != locale || !strings.Contains(w.Header().Get("Vary"), "Accept-Language") {
			t.Fatalf("%s: status=%d headers=%v", locale, w.Code, w.Header())
		}
		if !strings.Contains(w.Header().Get("Content-Security-Policy"), "default-src 'none'") || !strings.Contains(w.Header().Get("Content-Type"), "charset=utf-8") {
			t.Fatal("generated page lost CSP/UTF-8")
		}
		if !strings.Contains(w.Body.String(), `lang="`+locale+`"`) || !strings.Contains(w.Body.String(), "YurunaI18n.init(document)") {
			t.Fatal("generated page missing locale or runtime")
		}
		if i18n.DefaultManifest().Data[locale].Direction == "rtl" && !strings.Contains(w.Body.String(), `dir="rtl"`) {
			t.Fatal("generated page missing direction")
		}
		etag := w.Header().Get("ETag")
		repeat := get(locale, etag)
		if etag == "" || repeat.Code != http.StatusNotModified || repeat.Body.Len() != 0 || repeat.Header().Get("Content-Language") != locale {
			t.Fatal("generated page lost conditional cache contract")
		}
		if locale != "en-US" && get(locale, english.Header().Get("ETag")).Code != http.StatusOK {
			t.Fatal("cross-language validator reused")
		}
		if strings.Contains(w.Body.String(), `<script src=`) {
			t.Fatal("self-contained generated page added external script request")
		}
	}
}

func TestLabDashboardNegotiatesLocalizedDrafts(t *testing.T) {
	prior := localizedPages()
	defer func() { localizedPageStore = prior }()
	pages, err := i18n.NewPages(catalog.Catalogs, catalog.BrowserCatalogs, catalog.BrowserKernel, "auto", false)
	if err != nil {
		t.Fatal(err)
	}
	localizedPageStore = pages
	d := &daemon{}
	for _, tc := range []struct {
		header, locale, direction string
		script                    *unicode.RangeTable
	}{
		{"pt-BR", "pt-BR", "ltr", unicode.Latin},
		{"zh-CN", "zh-CN", "ltr", unicode.Han},
		{"zh-Hans,pt-BR;q=0.8,en;q=0.5", "zh-CN", "ltr", unicode.Han},
		{"he-IL", "he-IL", "rtl", unicode.Hebrew},
		{"he,pt-BR;q=0.8,en;q=0.5", "he-IL", "rtl", unicode.Hebrew},
		{"iw-IL", "he-IL", "rtl", unicode.Hebrew},
	} {
		t.Run(tc.header, func(t *testing.T) {
			r := httptest.NewRequest(http.MethodGet, "/landing", nil)
			r.Header.Set("Accept-Language", tc.header)
			w := httptest.NewRecorder()
			d.handleLabDashboard(w, r)
			if w.Code != http.StatusOK || w.Header().Get("Content-Language") != tc.locale || !strings.Contains(w.Header().Get("Vary"), "Accept-Language") {
				t.Fatalf("status=%d headers=%v", w.Code, w.Header())
			}
			body := w.Body.String()
			if !strings.Contains(body, `lang="`+tc.locale+`"`) || !strings.Contains(body, `dir="`+tc.direction+`"`) {
				t.Fatal("lab dashboard lost its negotiated language or direction")
			}
			if strings.Contains(body, "Everything this lab serves, and whether it is reachable right now.") || !strings.ContainsFunc(body, func(r rune) bool { return unicode.Is(tc.script, r) }) {
				t.Fatal("lab dashboard did not render the requested translation")
			}
			heading := pages.Catalog.Render("cache.storage", nil, tc.locale)
			_, storage, found := strings.Cut(body, ">"+heading+"</h2>")
			if !found || heading == "Storage" || !strings.ContainsFunc(heading, func(r rune) bool { return unicode.Is(tc.script, r) }) ||
				strings.Contains(storage, "NAS account:") || strings.Contains(storage, "NAS parent directory") ||
				strings.Count(storage, pages.Catalog.Render("cache.storage_unavailable", nil, tc.locale)) != 6 {
				t.Fatal("storage heading, labels or unavailable values are not localized")
			}
		})
	}
}
