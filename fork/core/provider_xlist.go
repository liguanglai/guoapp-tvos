package core

import (
	"context"
	"errors"
	"fmt"
	"regexp"
	"strconv"
	"strings"
	"time"
)

// X 源（xlist）：X 列表 https://x.com/i/lists/1900202714682056769 的视频媒体源。
//
// 数据链路（2026-12-29 起由用户的 R2 + Worker 管线接管，见 x-m3u8-notes/）：
// 抓取任务每小时往 R2 桶追加 ailuo-list.json → Worker 定时任务去重、筛掉
// 广告 / AI、生成播放列表 → https://x-list-m3u8.mzero.workers.dev/ailuo.m3u8。
// 线上播放列表是通用 IPTV 格式；这里同时认 xlist 格式（自定义 #EXT-X-* 标签，
// 早期 build_x_source.py 从仓库 x-source/ 生成，现已移出仓库）。
// 每条视频 = 一部「单集短剧」（海报、标题、作者），播放走 mp4 直链。
//
// 2026-12-27 由 lead 加入：三个上游文件的 case 分支在 fork/patches 里
// （provider_huangguo.go.patch、app_runtime.go.patch、app_build.go.patch）。

const sourceXList = "xlist"

// xListPageSize 与其他站源的目录页大小一致（剧场一页 20 张）。
const xListPageSize = 20

const xListCategoryName = "X 列表"

// xListSourceURLs 按顺序尝试：Worker 的 ailuo.m3u8 是线上主数据（每小时同步）；
// 仓库里曾提交过 x-source/x.m3u8（xlist 格式，已移出仓库），留作兜底。
var xListSourceURLs = []string{
	"https://x-list-m3u8.mzero.workers.dev/ailuo.m3u8",
	"https://raw.githubusercontent.com/liguanglai/guoapp-tvos/main/x-source/x.m3u8",
	"https://cdn.jsdelivr.net/gh/liguanglai/guoapp-tvos@main/x-source/x.m3u8",
}

type xListEntry struct {
	ID         string // tweet ID；IPTV 格式没有时留空，用视频地址兜底
	Title      string
	Author     string // handle，不含 @
	AuthorName string
	Poster     string
	TweetURL   string
	Text       string
	VideoURL   string
	Group      string // IPTV group-title（如「爱罗大赛」），当分类用
	Duration   time.Duration
}

// xListDateSuffix 匹配 IPTV 标题尾部的「 (2026-12-29)」。
var xListDateSuffix = regexp.MustCompile(`\s*\(\d{4}-\d{2}-\d{2}\)\s*$`)

// splitXListLabel 拆 #EXTINF 逗号后的标题部分，两种格式：
//   - xlist：「标题 | @作者」（标题里也可能含「 | @」，取最后一个分隔）；
//   - iptv：「@作者 - 标题 (日期)」，作者取首个 @ 词元，日期后缀去掉。
func splitXListLabel(label string) (title, author string) {
	label = strings.TrimSpace(label)
	if index := strings.LastIndex(label, " | @"); index >= 0 {
		return strings.TrimSpace(label[:index]), strings.TrimSpace(strings.TrimPrefix(label[index+3:], "@"))
	}
	if strings.HasPrefix(label, "@") {
		if space := strings.IndexAny(label, " \t"); space > 0 {
			handle := strings.TrimPrefix(label[:space], "@")
			rest := strings.TrimSpace(label[space+1:])
			rest = strings.TrimSpace(strings.TrimPrefix(rest, "-"))
			if handle != "" {
				return strings.TrimSpace(xListDateSuffix.ReplaceAllString(rest, "")), handle
			}
		}
	}
	return label, ""
}

// parseXListM3U8 解析播放列表：#EXTINF 开一条，其后的标签行（xlist 格式的
// #EXT-X-*）或属性（IPTV 的 tvg-logo / group-title）带元数据，第一行非标签、
// 非属性的行是视频 URL。同 ID（无 ID 时同 URL）重复只留第一条。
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
		line := strings.TrimSpace(raw)
		if line == "" {
			continue
		}
		if strings.HasPrefix(line, "#EXTINF:") {
			flush()
			value := strings.TrimSpace(strings.TrimPrefix(line, "#EXTINF:"))
			entry := xListEntry{}
			head, title := value, ""
			if comma := strings.IndexByte(value, ','); comma >= 0 {
				head = value[:comma]
				title = strings.TrimSpace(value[comma+1:])
			}
			fields := strings.Fields(head)
			if len(fields) > 0 {
				if seconds, err := strconv.ParseFloat(fields[0], 64); err == nil && seconds >= 0 {
					entry.Duration = time.Duration(seconds * float64(time.Second))
				}
				// IPTV 属性：tvg-logo / group-title（其余忽略）。
				for _, attribute := range fields[1:] {
					key, val, ok := strings.Cut(attribute, "=")
					if !ok {
						continue
					}
					val = strings.Trim(strings.TrimSpace(val), "\"")
					switch strings.ToLower(key) {
					case "tvg-logo":
						if entry.Poster == "" {
							entry.Poster = val
						}
					case "group-title":
						if entry.Group == "" {
							entry.Group = val
						}
					}
				}
			}
			entry.Title, entry.Author = splitXListLabel(title)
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
				if pending.Poster == "" {
					pending.Poster = value
				}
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

// xListFilter 搜索：标题、作者、作者名、文案、分组全部参与，逐词包含
// （与核心的本地搜索兜底同一套匹配规则）。
func xListFilter(entries []xListEntry, query string) []xListEntry {
	query = strings.TrimSpace(query)
	if query == "" {
		return entries
	}
	words := strings.Fields(query)
	var out []xListEntry
	for _, entry := range entries {
		haystack := hongguoSearchText(strings.Join([]string{entry.Title, entry.Author, entry.AuthorName, entry.Text, entry.Group}, " "))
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
	category := xListCategoryName
	if entry.Group != "" {
		category = entry.Group
	}
	drama := Drama{
		ID: providerDramaID(sourceXList, entry.ID), Source: sourceXList, SourceID: entry.ID,
		Title: entry.Title, Name: entry.Title,
		Desc: entry.Text, Intro: entry.Text,
		Cover: entry.Poster, CoverURL: entry.Poster, Poster: entry.Poster,
		EpisodeCount: 1, TotalEpisode: 1,
		Category: category, CategoryName: category,
		Producer: producer,
		Tags:     []string{"X"},
	}
	if entry.Duration > 0 {
		drama.Duration = entry.Duration.Round(time.Second).String()
	}
	return drama
}

// fetchXListPlaylist 依次尝试 xListSourceURLs，取第一个能解析出播放列表的。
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
		lastErr = errors.New("X 源没有返回播放列表")
	}
	return nil, lastErr
}

// fetchXListCatalogPage 目录 / 搜索共用：拉全量播放列表（几百条的小文件），
// 过滤后按 xListPageSize 分页。列表为空时返回空列表（核心报「站源暂未返回剧集」）。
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
		key := entry.ID
		if key == "" {
			key = entry.VideoURL
		}
		if key != sourceID {
			continue
		}
		chapter := Chapter{
			ID:       providerChapterID(sourceXList, key, "1"),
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
