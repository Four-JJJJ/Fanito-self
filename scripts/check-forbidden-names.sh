#!/bin/bash
# 检查仓库里有没有出现其他 App 的名字（界面文案、代码、注释、文档都算）。
# 名单用 base64 存放，免得名字本身出现在仓库里；NOTICE 和 LICENSE 按许可证要求必须写明上游，不在检查范围内。
set -euo pipefail
cd "$(dirname "$0")/.."
pattern="$(printf '%s' 'ZmFuYmFyfG1hY29zLXNtYy1mYW58ZXhlbGJhbnxtYWN0b3B8c21jZmFuY29udHJvbHxpc3RhdCBtZW51c3x0ZyBwcm98bWFjcyBmYW4gY29udHJvbHxjb2RlZWRnZXxkaXNraXQ=' | base64 --decode)"
if git grep -I -i -n -E "$pattern" -- . ':(exclude)NOTICE' ':(exclude)LICENSE'; then
    echo "发现其他 App 的名字，请改成不点名的说法。" >&2
    exit 1
fi
echo "未发现其他 App 的名字。"
