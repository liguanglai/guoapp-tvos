package core

import (
	"context"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

const xListFixture = "#EXTM3U\n" +
	"#EXT-X-LIST:1900202714682056769\n" +
	"#EXT-X-UPDATED:2026-12-27T19:00:00+09:00\n" +
	"#EXT-X-COUNT:2\n" +
	"#EXT-X-SOURCE:https://x.com/i/lists/1900202714682056769\n" +
	"#EXTINF:42.5,街头即兴吉他弹唱 | @realcreator\n" +
	"#EXT-X-VIDEO-ID:1993456789012345678\n" +
	"#EXT-X-AUTHOR:realcreator\n" +
	"#EXT-X-AUTHOR-NAME:真人创作者\n" +
	"#EXT-X-POSTER:https://pbs.twimg.com/one.jpg\n" +
	"#EXT-X-TWEET:https://x.com/i/status/1993456789012345678\n" +
	"#EXT-X-TEXT:傍晚的涩谷街头\n" +
	"https://video.twimg.com/ext_tw_video/1/one.mp4?tag=12\n" +
	"#EXTINF:18,橘猫的午后 | @cat_lover_9\n" +
	"#EXT-X-VIDEO-ID:1993456789012345682\n" +
	"#EXT-X-SOME-UNKNOWN-TAG:whatever\n" +
	"https://video.twimg.com/ext_tw_video/2/two.mp4\n"

// xListFixtureDownloader 返回一个走 httptest 的 Downloader 和主地址。
func xListFixtureDownloader(t *testing.T, handler http.HandlerFunc) (*Downloader, string, func()) {
	t.Helper()
	server := httptest.NewServer(handler)
	d := &Downloader{cfg: Config{Retries: 1}, client: server.Client(),
		limiter: newRequestLimiter(3, 0), providerHosts: map[string]string{}}
	return d, server.URL + "/x.m3u8", server.Close
}

func withXListURLs(t *testing.T, addresses ...string) {
	t.Helper()
	saved := xListSourceURLs
	xListSourceURLs = addresses
	t.Cleanup(func() { xListSourceURLs = saved })
}

func TestParseXListM3U8Entries(t *testing.T) {
	entries, err := parseXListM3U8(xListFixture)
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) != 2 {
		t.Fatalf("want 2 entries, got %d", len(entries))
	}
	first := entries[0]
	if first.ID != "1993456789012345678" || first.Author != "realcreator" || first.AuthorName != "真人创作者" {
		t.Errorf("first entry identity wrong: %+v", first)
	}
	if first.Title != "街头即兴吉他弹唱" || first.Poster != "https://pbs.twimg.com/one.jpg" ||
		first.TweetURL != "https://x.com/i/status/1993456789012345678" || first.Text != "傍晚的涩谷街头" {
		t.Errorf("first entry metadata wrong: %+v", first)
	}
	if first.Duration != 42*time.Second+500*time.Millisecond {
		t.Errorf("duration wrong: %v", first.Duration)
	}
	if first.VideoURL != "https://video.twimg.com/ext_tw_video/1/one.mp4?tag=12" {
		t.Errorf("video url wrong: %q", first.VideoURL)
	}
	second := entries[1]
	if second.ID != "1993456789012345682" || second.Title != "橘猫的午后" || second.Author != "cat_lover_9" {
		t.Errorf("second entry wrong: %+v", second)
	}
	if second.Poster != "" || second.Text != "" {
		t.Errorf("missing tags should stay empty: %+v", second)
	}
}

func TestParseXListM3U8EdgeCases(t *testing.T) {
	entries, err := parseXListM3U8("")
	if err != nil || len(entries) != 0 {
		t.Fatalf("empty body: %v %d", err, len(entries))
	}
	body := "#EXTM3U\n" +
		"#EXT-X-VIDEO-ID:orphan\n" + // 没有 #EXTINF 的孤立标签：跳过
		"#EXTINF:1,a | @x\n" +
		"#EXT-X-VIDEO-ID:dup\n" +
		"https://video.twimg.com/keep.mp4\n" + // 第一条 dup：保留
		"#EXTINF:1,a | @x\n" +
		"#EXT-X-VIDEO-ID:dup\n" +
		"https://video.twimg.com/drop.mp4\n" + // 重复 ID：剔除
		"#EXTINF:2,b | @x\n" +
		"https://video.twimg.com/noid.mp4\n" + // 没有 VIDEO-ID：用视频地址兜底
		"orphan-line\n" + // 非 http 行：跳过
		"#EXTINF:3,c | @x\n#EXT-X-VIDEO-ID:dup\nhttps://video.twimg.com/dup3.mp4\n" // 重复 ID：剔除
	entries, err = parseXListM3U8(body)
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) != 2 {
		t.Fatalf("want 2 entries, got %d: %+v", len(entries), entries)
	}
	if entries[0].VideoURL != "https://video.twimg.com/keep.mp4" || entries[0].ID != "dup" || entries[0].Title != "a" {
		t.Errorf("first entry wrong: %+v", entries[0])
	}
	if entries[1].VideoURL != "https://video.twimg.com/noid.mp4" || entries[1].ID != "" || entries[1].Title != "b" {
		t.Errorf("second entry wrong: %+v", entries[1])
	}
}

func TestSplitXListLabel(t *testing.T) {
	title, author := splitXListLabel("标题 | @作者")
	if title != "标题" || author != "作者" {
		t.Errorf("split wrong: %q %q", title, author)
	}
	title, author = splitXListLabel("没有作者")
	if title != "没有作者" || author != "" {
		t.Errorf("no-author split wrong: %q %q", title, author)
	}
	// IPTV 格式：「@作者 - 标题 (日期)」
	title, author = splitXListLabel("@viralSnapxpppp - 从今天开始更新，纯免费 (2026-12-29)")
	if title != "从今天开始更新，纯免费" || author != "viralSnapxpppp" {
		t.Errorf("iptv split wrong: %q %q", title, author)
	}
	title, author = splitXListLabel("@priscila_f2025 - 早泄男射了 我还没爽怎么办 (2026-12-28)")
	if title != "早泄男射了 我还没爽怎么办" || author != "priscila_f2025" {
		t.Errorf("iptv split 2 wrong: %q %q", title, author)
	}
	title, author = splitXListLabel("@someone - 没有日期后缀")
	if title != "没有日期后缀" || author != "someone" {
		t.Errorf("iptv no-date split wrong: %q %q", title, author)
	}
	title, author = splitXListLabel("@handleonly")
	if title != "@handleonly" || author != "" {
		t.Errorf("iptv handle-only wrong: %q %q", title, author)
	}
}

func TestXListFilter(t *testing.T) {
	entries, err := parseXListM3U8(xListFixture)
	if err != nil {
		t.Fatal(err)
	}
	if got := xListFilter(entries, ""); len(got) != 2 {
		t.Fatalf("empty query should keep all: %d", len(got))
	}
	if got := xListFilter(entries, "吉他"); len(got) != 1 || got[0].ID != "1993456789012345678" {
		t.Errorf("title filter wrong: %+v", got)
	}
	if got := xListFilter(entries, "cat_lover"); len(got) != 1 || got[0].ID != "1993456789012345682" {
		t.Errorf("author filter wrong: %+v", got)
	}
	if got := xListFilter(entries, "涩谷"); len(got) != 1 {
		t.Errorf("text filter wrong: %+v", got)
	}
	if got := xListFilter(entries, "不存在"); len(got) != 0 {
		t.Errorf("no-match filter wrong: %+v", got)
	}
}

func TestFetchXListCatalogPagePagination(t *testing.T) {
	var body strings.Builder
	body.WriteString("#EXTM3U\n#EXT-X-COUNT:25\n")
	for i := 0; i < 25; i++ {
		body.WriteString(fmt.Sprintf("#EXTINF:1,视频 %d | @author%d\n#EXT-X-VIDEO-ID:%d\nhttps://video.twimg.com/v%d.mp4\n", i, i, 100+i, i))
	}
	d, address, close := xListFixtureDownloader(t, func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, body.String())
	})
	defer close()
	withXListURLs(t, address)

	ctx := context.Background()
	page1, more1, err := d.fetchXListCatalogPage(ctx, 1, "", "")
	if err != nil {
		t.Fatal(err)
	}
	if len(page1) != 20 || !more1 {
		t.Fatalf("page1: %d items, more=%v", len(page1), more1)
	}
	if page1[0].ID != "xlist:100" || page1[0].Source != sourceXList || page1[0].Title != "视频 0" {
		t.Errorf("drama shape wrong: %+v", page1[0])
	}
	page2, more2, err := d.fetchXListCatalogPage(ctx, 2, "", "")
	if err != nil {
		t.Fatal(err)
	}
	if len(page2) != 5 || more2 {
		t.Fatalf("page2: %d items, more=%v", len(page2), more2)
	}
	page3, _, err := d.fetchXListCatalogPage(ctx, 3, "", "")
	if err != nil || len(page3) != 0 {
		t.Fatalf("page3: %d items, err=%v", len(page3), err)
	}
}

func TestFetchXListSearchPage(t *testing.T) {
	d, address, close := xListFixtureDownloader(t, func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, xListFixture)
	})
	defer close()
	withXListURLs(t, address)

	items, _, err := d.fetchXListCatalogPage(context.Background(), 1, "", "猫")
	if err != nil {
		t.Fatal(err)
	}
	if len(items) != 1 || items[0].ID != "xlist:1993456789012345682" {
		t.Fatalf("search wrong: %+v", items)
	}
}

func TestFetchXListDetailAndChapters(t *testing.T) {
	d, address, close := xListFixtureDownloader(t, func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, xListFixture)
	})
	defer close()
	withXListURLs(t, address)

	drama, chapters, err := d.fetchXListDetail(context.Background(), "1993456789012345678")
	if err != nil {
		t.Fatal(err)
	}
	if drama.ID != "xlist:1993456789012345678" || drama.Title != "街头即兴吉他弹唱" || drama.Producer != "真人创作者" {
		t.Errorf("drama wrong: %+v", drama)
	}
	if drama.Cover != "https://pbs.twimg.com/one.jpg" {
		t.Errorf("cover wrong: %v", drama.Cover)
	}
	if len(chapters) != 1 {
		t.Fatalf("want 1 chapter, got %d", len(chapters))
	}
	chapter := chapters[0]
	if chapter.VideoURL != "https://video.twimg.com/ext_tw_video/1/one.mp4?tag=12" ||
		chapter.Referer != "https://x.com/" || chapter.Source != sourceXList {
		t.Errorf("chapter wrong: %+v", chapter)
	}
	if _, _, err := d.fetchXListDetail(context.Background(), "nope"); err == nil {
		t.Error("missing video should error")
	}
}

func TestFetchXListPlaylistFallsBackToSecondURL(t *testing.T) {
	d, address, close := xListFixtureDownloader(t, func(w http.ResponseWriter, r *http.Request) {
		if strings.Contains(r.URL.Path, "bad") {
			w.WriteHeader(http.StatusInternalServerError)
			return
		}
		fmt.Fprint(w, xListFixture)
	})
	defer close()
	bad := strings.TrimSuffix(address, "/x.m3u8") + "/bad.m3u8"
	good := strings.TrimSuffix(address, "/x.m3u8") + "/good.m3u8"
	withXListURLs(t, bad, good)

	entries, err := d.fetchXListPlaylist(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) != 2 {
		t.Fatalf("fallback failed: %d entries", len(entries))
	}
}

// TestParseXListM3U8IptvFormat 线上 Worker 的 ailuo.m3u8 是通用 IPTV 格式：
// 时长后带 tvg-logo / group-title 属性，标题是「@作者 - 文案 (日期)」，
// 没有 #EXT-X-* 标签。tvg-logo 当海报，group-title 当分类。
func TestParseXListM3U8IptvFormat(t *testing.T) {
	body := "#EXTM3U\n" +
		"#EXTINF:515 tvg-logo=\"https://pbs.twimg.com/thumb/a.jpg\" group-title=\"爱罗大赛\",@viralSnapxpppp - 从今天开始更新各大福利姬定制视频，纯免费不是预览 (2026-12-29)\n" +
		"https://video.twimg.com/amplify_video/2137289482994892800/vid/avc1/1080x1920/SIQ8KW08go37cOiB.mp4\n" +
		"#EXTINF:24 tvg-logo=\"https://example.com/b.jpg\" group-title=\"爱罗大赛\",@priscila_f2025 - 早泄男射了 我还没爽怎么办 (2026-12-28)\n" +
		"https://video.twimg.com/amplify_video/2137645655069974529/vid/avc1/720x1316/J1MWiAfTOnbdZ-Z-.mp4?tag=14\n"
	entries, err := parseXListM3U8(body)
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) != 2 {
		t.Fatalf("iptv playlist should have 2 entries, got %d", len(entries))
	}
	first := entries[0]
	if first.Author != "viralSnapxpppp" || first.Group != "爱罗大赛" {
		t.Errorf("iptv author/group wrong: %q %q", first.Author, first.Group)
	}
	if first.Title != "从今天开始更新各大福利姬定制视频，纯免费不是预览" {
		t.Errorf("iptv title wrong: %q", first.Title)
	}
	if first.Poster != "https://pbs.twimg.com/thumb/a.jpg" {
		t.Errorf("tvg-logo should be poster: %q", first.Poster)
	}
	if first.Duration != 515*time.Second {
		t.Errorf("duration should be 515s, got %s", first.Duration)
	}
	if !strings.HasSuffix(first.VideoURL, "SIQ8KW08go37cOiB.mp4") {
		t.Errorf("video url wrong: %q", first.VideoURL)
	}
	if entries[1].ID != "" || entries[1].Author != "priscila_f2025" {
		t.Errorf("second entry wrong: %q %q", entries[1].ID, entries[1].Author)
	}
	if drama := xListDrama(first); drama.Category != "爱罗大赛" || drama.CategoryName != "爱罗大赛" {
		t.Errorf("group should be category: %q %q", drama.Category, drama.CategoryName)
	}
	plain := xListEntry{ID: "1", Title: "x", VideoURL: "https://v/1.mp4"}
	if drama := xListDrama(plain); drama.Category != xListCategoryName {
		t.Errorf("no-group fallback category wrong: %q", drama.Category)
	}
}
