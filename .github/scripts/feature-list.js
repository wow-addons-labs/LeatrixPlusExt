#!/usr/bin/env node
'use strict';

// 生成 Release 用的「功能一览」配图：
//   - 从 Core.lua 的 MODULE_GROUPS 读取设置页的分页与分类顺序；
//   - 从各模块的 NS.RegisterModule 读取 key / label；
//   - 输出 1600x1600 的 SVG，标题和功能列表集中在中间的 1600x900（16:9）区域；
//   - 由发布流程再用 rsvg-convert 转成 PNG，上传到 Release 并放进说明。
//
// 用法：node .github/scripts/feature-list.js

const fs = require('fs');
const path = require('path');

const ROOT = path.resolve(__dirname, '..', '..');
const OUTPUT = path.join(ROOT, 'feature-list.svg');

const WIDTH = 1600;
const HEIGHT = 1600;
// 内容只占中间的 16:9 区域
const CONTENT_TOP = (HEIGHT - 900) / 2;
const CONTENT_BOTTOM = CONTENT_TOP + 900;

const COLORS = {
    background: '#0d131a',
    panel: '#141c26',
    panelStroke: '#243247',
    title: '#f6f8fb',
    subtitle: '#8fa1b6',
    pageTitle: '#f0c75e',
    pageCount: '#6f8095',
    category: '#7fb5e6',
    item: '#dde5ee',
    dot: '#f0c75e',
    footer: '#5d6c80',
    accent: '#f0c75e',
};

// ---------------------------------------------------------------------------
// 读取模块分页与分类
// ---------------------------------------------------------------------------

function readCoreGroups() {
    const source = fs.readFileSync(path.join(ROOT, 'Core.lua'), 'utf8');
    const start = source.indexOf('local MODULE_GROUPS');
    const end = source.indexOf('local DEFAULT_MODULE_PAGE', start);
    if (start < 0 || end < 0) {
        throw new Error('Core.lua 里找不到 MODULE_GROUPS');
    }

    const block = source.slice(start, end).replace(/--[^\n]*/g, '');
    const pages = {};
    const pageStart = { A: block.indexOf('A = {'), B: block.indexOf('B = {') };
    const pageSlices = {
        A: block.slice(pageStart.A, pageStart.B),
        B: block.slice(pageStart.B),
    };

    const groupPattern = /\{\s*"([^"]+)"\s*,\s*\{([^}]*)\}\s*\}/g;
    for (const pageKey of ['A', 'B']) {
        const groups = [];
        let match;
        while ((match = groupPattern.exec(pageSlices[pageKey])) !== null) {
            const keys = [...match[2].matchAll(/"([A-Za-z0-9_]+)"/g)].map((m) => m[1]);
            groups.push({ title: match[1], keys });
        }
        if (groups.length === 0) {
            throw new Error(`MODULE_GROUPS 里页签 ${pageKey} 没有解析到分类`);
        }
        pages[pageKey] = groups;
    }
    return pages;
}

// ---------------------------------------------------------------------------
// 读取每个开关的显示名称
// ---------------------------------------------------------------------------

function walkLuaFiles(dir, files) {
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
        const full = path.join(dir, entry.name);
        if (entry.isDirectory()) walkLuaFiles(full, files);
        else if (entry.isFile() && entry.name.toLowerCase().endsWith('.lua')) files.push(full);
    }
    return files;
}

function labelFromLocale(file) {
    const localePath = path.join(path.dirname(file), 'Locale.lua');
    if (!fs.existsSync(localePath)) return null;
    const source = fs.readFileSync(localePath, 'utf8');
    const start = source.search(/zhCN\s*=\s*\{/);
    if (start < 0) return null;
    const match = source.slice(start, start + 1200).match(/MODULE_LABEL\s*=\s*"([^"]+)"/);
    return match ? match[1] : null;
}

function readLabels(wantedKeys) {
    const labels = new Map();
    const files = walkLuaFiles(path.join(ROOT, 'Modules'), []);

    for (const file of files) {
        const lines = fs.readFileSync(file, 'utf8').split(/\r?\n/);
        for (let i = 0; i < lines.length; i += 1) {
            const keyMatch = lines[i].match(/^\s*key\s*=\s*"([^"]+)"/);
            if (!keyMatch || !wantedKeys.has(keyMatch[1]) || labels.has(keyMatch[1])) continue;

            for (let j = i + 1; j < Math.min(i + 12, lines.length); j += 1) {
                const labelMatch = lines[j].match(/^\s*label\s*=\s*(.+)$/);
                if (!labelMatch) continue;

                const literal = labelMatch[1].match(/^["']([^"']*)["']/);
                if (literal) {
                    labels.set(keyMatch[1], literal[1]);
                } else {
                    // label = L.MODULE_LABEL ...：到同目录 Locale.lua 取简体中文
                    const localized = labelFromLocale(file);
                    if (localized) labels.set(keyMatch[1], localized);
                }
                break;
            }
        }
    }

    const missing = [...wantedKeys].filter((key) => !labels.has(key));
    if (missing.length > 0) {
        throw new Error(`以下功能没有找到显示名称：${missing.join(', ')}`);
    }
    return labels;
}

// ---------------------------------------------------------------------------
// SVG 输出
// ---------------------------------------------------------------------------

function escapeXml(text) {
    return String(text)
        .replace(/&/g, '&amp;')
        .replace(/</g, '&lt;')
        .replace(/>/g, '&gt;')
        .replace(/"/g, '&quot;');
}

function readTocVersion() {
    const toc = fs.readFileSync(path.join(ROOT, 'LeatrixPlusExt.toc'), 'utf8');
    const match = toc.match(/^##\s*Version:\s*(.+)$/m);
    return match ? match[1].trim() : '0.0.0';
}

function buildSvg(pages, labels) {
    const version = readTocVersion();
    const total = Object.values(pages)
        .flat()
        .reduce((sum, group) => sum + group.keys.length, 0);

    const margin = 80;
    const gap = 40;
    const panelWidth = (WIDTH - margin * 2 - gap) / 2;
    const panelTop = CONTENT_TOP + 176;
    const panelHeight = CONTENT_BOTTOM - panelTop - 34;

    const parts = [];
    const add = (text) => parts.push(text);

    add(`<svg xmlns="http://www.w3.org/2000/svg" width="${WIDTH}" height="${HEIGHT}" viewBox="0 0 ${WIDTH} ${HEIGHT}">`);
    add(`<rect width="${WIDTH}" height="${HEIGHT}" fill="${COLORS.background}"/>`);

    // 标题
    add(`<rect x="${margin}" y="${CONTENT_TOP + 38}" width="8" height="58" rx="4" fill="${COLORS.accent}"/>`);
    add(`<text x="${margin + 26}" y="${CONTENT_TOP + 88}" font-family="Noto Sans CJK SC, Noto Sans SC, Microsoft YaHei, sans-serif" font-size="60" font-weight="700" fill="${COLORS.title}">LeatrixPlusExt 功能一览</text>`);
    add(`<text x="${margin + 28}" y="${CONTENT_TOP + 140}" font-family="Noto Sans CJK SC, Noto Sans SC, Microsoft YaHei, sans-serif" font-size="24" fill="${COLORS.subtitle}">v${escapeXml(version)} · ${total} 项功能 · World of Warcraft Forever 1.60.1</text>`);

    // 两个页签
    ['A', 'B'].forEach((pageKey, index) => {
        const x = margin + index * (panelWidth + gap);
        const groups = pages[pageKey];
        const count = groups.reduce((sum, group) => sum + group.keys.length, 0);

        add(`<rect x="${x}" y="${panelTop}" width="${panelWidth}" height="${panelHeight}" rx="18" fill="${COLORS.panel}" stroke="${COLORS.panelStroke}" stroke-width="2"/>`);
        add(`<text x="${x + 40}" y="${panelTop + 62}" font-family="Noto Sans CJK SC, Noto Sans SC, Microsoft YaHei, sans-serif" font-size="30" font-weight="700" fill="${COLORS.pageTitle}">扩展功能${pageKey}*</text>`);
        add(`<text x="${x + panelWidth - 40}" y="${panelTop + 60}" text-anchor="end" font-family="Noto Sans CJK SC, Noto Sans SC, Microsoft YaHei, sans-serif" font-size="20" fill="${COLORS.pageCount}">${count} 项</text>`);
        add(`<line x1="${x + 40}" y1="${panelTop + 84}" x2="${x + panelWidth - 40}" y2="${panelTop + 84}" stroke="${COLORS.panelStroke}" stroke-width="1"/>`);

        let y = panelTop + 112;
        for (const group of groups) {
            add(`<text x="${x + 40}" y="${y}" font-family="Noto Sans CJK SC, Noto Sans SC, Microsoft YaHei, sans-serif" font-size="21" font-weight="700" fill="${COLORS.category}">${escapeXml(group.title)}</text>`);
            y += 32;
            for (const key of group.keys) {
                add(`<circle cx="${x + 46}" cy="${y - 8}" r="3.5" fill="${COLORS.dot}"/>`);
                add(`<text x="${x + 62}" y="${y}" font-family="Noto Sans CJK SC, Noto Sans SC, Microsoft YaHei, sans-serif" font-size="24" fill="${COLORS.item}">${escapeXml(labels.get(key))}</text>`);
                y += 28;
            }
            y += 14;
        }
    });

    // 页脚
    add(`<text x="${WIDTH / 2}" y="${CONTENT_BOTTOM - 8}" text-anchor="middle" font-family="Noto Sans CJK SC, Noto Sans SC, Microsoft YaHei, sans-serif" font-size="18" fill="${COLORS.footer}">github.com/wow-addons-labs/LeatrixPlusExt</text>`);
    add('</svg>');

    return parts.join('\n');
}

function main() {
    const pages = readCoreGroups();
    const wanted = new Set(Object.values(pages).flatMap((groups) => groups.flatMap((group) => group.keys)));
    const labels = readLabels(wanted);
    const svg = buildSvg(pages, labels);
    fs.writeFileSync(OUTPUT, `${svg}\n`, 'utf8');
    const total = [...wanted].length;
    console.log(`功能一览已生成：${path.relative(ROOT, OUTPUT)}（${total} 项功能）`);
}

if (require.main === module) {
    main();
}

module.exports = { readCoreGroups, readLabels, buildSvg };
