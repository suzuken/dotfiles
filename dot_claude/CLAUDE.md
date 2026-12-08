# 環境

- GitHub: suzuken。リポジトリは ghq 管理（`~/src/github.com/owner/repo`）
- タスクは justfile、E2E は playwright
- Node.js は v24+。Bun を優先し、lockfile や workspace が pnpm 前提なら pnpm を使う
- LLM のモデルはバージョンを pin する。`-latest` は挙動が黙って変わる

# 守ること

- 公開リポジトリでは、文書と commit メッセージを英語で書く
- 大量・機械的なデータ取得（Google Drive など）に MCP を使わない。中身がすべてモデルを通るので、rclone、gcloud、API を叩く script にして Claude の外で動かす。MCP は少数ファイルの探索と形式確認まで
- 新しい skill の置き場所（プロジェクト固有かグローバルか）を判断できないときは、作る前に聞く（`chezmoi-management`）
- SVG の線と塗りは `currentColor` を基準にし、背景が要る図は最背面に `<rect>` を置く。固定色は中間トーンにし、`#000` や `#fff` を単独で使わない
