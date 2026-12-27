package core

import (
	"context"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"time"
)

// X 源（xlist）：X 列表 https://x.com/i/lists/1900202714682056769 的视频媒体源。
//
// 数据链路：grok bot 登录抓取列表 → 写 x-source/inbox/*.json →
// x-source/build_x_source.py 剔除 AI 短剧、生成 x-source/x.m3u8 → 提交进本仓库 →
// 这里按 URL 拉取 M3U8，把每条视频当成一部「单集短剧」（海报、标题、作者），
// 播放走 mp4 直链。格式与字段约定见 x-source/README.md。
//
// 2026-12-27 由 lead 加入：三个上游文件的 case 分支在 fork/patches 里
// （provider_huangguo.go.patch、app_runtime.go.patch、app_build.go.patch）。

const sourceXList = "xlist"

// xListPageSize 与其他站源的目录页大小一致（剧场一页 20 张）。
const xListPageSize = 20

const xListCategoryName = "X 列表"

// xListSourceURLs 按顺序尝试：raw 永远最新，jsDelivr 兜底（缓存可能略旧）。
var xListSourceURLs = []string{
	"https://raw.githubusercontent.com/liguanglai/guoapp-tvos/main/x-source/x.m3u8",
	"https://cdn.jsdelivr.net/gh/liguanglai/guoapp-tvos@main/x-source/x.m3u8",
}

type xListEntry struct {
	ID         string // tweet ID，去重键
	Title      string
	Author     string // handle，不含 @
	AuthorName string
	Poster     string
	TweetURL   string
	Text       string
	VideoURL   string
	Duration   time.Duration
}

// splitXListLabel 拆 #EXTINF 的标题部分：渲染约定是「标题 | @作者」。
func splitXListLabel(label string) (title, author string) {
	if index := strings.LastIndex(label, " | @"); index >= 0 {
		return strings.TrimSpace(label[:index]), strings.TrimSpace(strings.TrimPrefix(label[index+3:], "@"))
	}
	return strings.TrimSpace(label), ""
}

// parseXListM3U8 解析 x.m3u8：#EXTINF 开一条，#EXT-X-* 标签带元数据，
// 之后第一行非标签行是视频 URL。未知标签跳过；没有 #EXTINF 的 URL 行跳过。
// 同 ID 重复时保留第一条（构建脚本已去重，这里只兜底）。
func parseXListM3U8(body string) ([]xListEntry, error) {
	var entries []xListEntry
	seen := map[string]bool{}
	var pending *xListEntry
	flush := func() {
		if pending == nil {
			return
		}
		entry := *pending
		key := entry.ID
		if key == "" {
			key = entry.VideoURL
		}
		if entry.VideoURL != "" && key != "" && !seen[key] {
			if entry.Title == "" {
				entry.Title = xListFallbackTitle(entry.Author)
			}
			seen[key] = true
			entries = append(entries, entry)
		}
		pending = nil
	}
	for _, raw := range strings.Split(body, "\n") {
		line := strings.TrimSpace(strings.TrimPrefix(raw, "\r"))
		if line == "" {
			continue
		}
		if strings.HasPrefix(line, "#EXTINF:") {
			flush()
			value := strings.TrimSpace(strings.TrimPrefix(line, "#EXTINF:"))
			entry := xListEntry{}
			label := value
			if comma := strings.IndexByte(value, ','); comma >= 0 {
				label = strings.TrimSpace(value[comma+1:])
				if seconds, err := strconv.ParseFloat(strings.TrimSpace(value[:comma]), 64); err == nil && seconds >= 0 {
					entry.Duration = time.Duration(seconds * float64(time.Second))
				}
			}
			entry.Title, entry.Author = splitXListLabel(label)
			pending = &entry
			continue
		}
		if strings.HasPrefix(line, "#") {
			if pending == nil {
				continue
			}
			name, value, _ := strings.Cut(line, ":")
			name = strings.ToUpper(strings.TrimSpace(name))
			value = strings.TrimSpace(value)
			switch name {
			case "#EXT-X-VIDEO-ID":
				pending.ID = value
			case "#EXT-X-AUTHOR":
				pending.Author = strings.TrimPrefix(value, "@")
			case "#EXT-X-AUTHOR-NAME":
				pending.AuthorName = value
			case "#EXT-X-POSTER":
				pending.Poster = value
			case "#EXT-X-TWEET":
				pending.TweetURL = value
			case "#EXT-X-TEXT":
				pending.Text = value
			}
			continue
		}
		if !strings.HasPrefix(line, "http://") && !strings.HasPrefix(line, "https://") {
			continue
		}
		if pending == nil {
			pending = &xListEntry{}
		}
		pending.VideoURL = line
		flush()
	}
	flush()
	return entries, nil
}

func xListFallbackTitle(author string) string {
	if author = strings.TrimSpace(author); author != "" {
		return "@" + author + " 的视频"
	}
	return "X 视频"
}

// xListFilter 搜索：标题、作者、作者名、文案全部参与，逐词包含（与核心
// 的本地搜索兜底同一套匹配规则）。
func xListFilter(entries []xListEntry, query string) []xListEntry {
	query = strings.TrimSpace(query)
	if query == "" {
		return entries
	}
	words := strings.Fields(query)
	var out []xListEntry
	for _, entry := range entries {
		haystack := hongguoSearchText(strings.Join([]string{entry.Title, entry.Author, entry.AuthorName, entry.Text}, " "))
		matches := true
		for _, word := range words {
			if !strings.Contains(haystack, hongguoSearchText(word)) {
				matches = false
				break
			}
		}
		if matches {
			out = append(out, entry)
		}
	}
	return out
}

func xListDrama(entry xListEntry) Drama {
	producer := firstNonEmpty(entry.AuthorName, "@"+entry.Author)
	drama := Drama{
		ID: providerDramaID(sourceXList, entry.ID), Source: sourceXList, SourceID: entry.ID,
		Title: entry.Title, Name: entry.Title,
		Desc: entry.Text, Intro: entry.Text,
		Cover: entry.Poster, CoverURL: entry.Poster, Poster: entry.Poster,
		EpisodeCount: 1, TotalEpisode: 1,
		Category: xListCategoryName, CategoryName: xListCategoryName,
		Producer: producer,
		Tags:     []string{"X"},
	}
	if entry.Duration > 0 {
		drama.Duration = entry.Duration.Round(time.Second).String()
	}
	return drama
}

// fetchXListPlaylist 依次尝试 xListSourceURLs，取第一个能解析出 M3U8 的。
func (d *Downloader) fetchXListPlaylist(ctx context.Context) ([]xListEntry, error) {
	var lastErr error
	for _, address := range xListSourceURLs {
		body, err := d.fetchProviderText(ctx, address, "")
		if err != nil {
			lastErr = err
			continue
		}
		entries, err := parseXListM3U8(body)
		if err != nil {
			lastErr = err
			continue
		}
		return entries, nil
	}
	if lastErr == nil {
		lastErr = errors.New("X 源没有返回 M3U8")
	}
	return nil, lastErr
}

// fetchXListCatalogPage 目录 / 搜索共用：拉全量 M3U8（一个很小的文件），
// 过滤后按 xListPageSize 分页。M3U8 为空时返回空列表（核心报「站源暂未返回剧集」）。
func (d *Downloader) fetchXListCatalogPage(ctx context.Context, page int, category, query string) ([]Drama, bool, error) {
	entries, err := d.fetchXListPlaylist(ctx)
	if err != nil {
		return nil, false, err
	}
	filtered := xListFilter(entries, query)
	if page < 1 {
		page = 1
	}
	start := (page - 1) * xListPageSize
	if start >= len(filtered) {
		return []Drama{}, false, nil
	}
	end := start + xListPageSize
	if end > len(filtered) {
		end = len(filtered)
	}
	dramas := make([]Drama, 0, end-start)
	for _, entry := range filtered[start:end] {
		dramas = append(dramas, xListDrama(entry))
	}
	return dramas, end < len(filtered), nil
}

// fetchXListDetail 单条视频 = 一部剧一集。播放地址就是 mp4 直链，
// Referer 给 x.com（video.twimg.com 一般不校验，但更稳）。
func (d *Downloader) fetchXListDetail(ctx context.Context, sourceID string) (Drama, []Chapter, error) {
	sourceID = strings.TrimSpace(sourceID)
	entries, err := d.fetchXListPlaylist(ctx)
	if err != nil {
		return Drama{}, nil, err
	}
	for _, entry := range entries {
		if entry.ID != sourceID {
			continue
		}
		chapter := Chapter{
			ID:       providerChapterID(sourceXList, entry.ID, "1"),
			Source:   sourceXList,
			Title:    entry.Title,
			VideoURL: entry.VideoURL,
			Referer:  "https://x.com/",
			PageURL:  entry.TweetURL,
		}
		return xListDrama(entry), []Chapter{chapter}, nil
	}
	return Drama{}, nil, fmt.Errorf("X 源里没有这条视频: %s", sourceID)
}
