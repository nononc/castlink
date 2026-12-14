#!/bin/bash
# [裁:CarPlay同机 开始]
# 发布之前查一遍：这个安装包里有没有不该发出去的东西。
#
# 带着配件证书的安装包里有私钥，只能留在自己的电脑和手机上（打包时放进去的是 Tools/xcode/embed-identity.sh）。
# 要发给别人的包必须是 CASTLINK_EMBED_IDENTITY=NO 打的、而且是不签名的构建——别人装上之后在设置里导入自己的证书。
# 这个脚本只查、不改、不发布；查出来就拒绝（退出码 1），由人去重新打包。
#
# 用法：Tools/xcode/check-release-package.sh <路径>
#   路径可以是目录（CastLink.app、.xcarchive、解开的 Payload）或者 zip（.ipa）。.ipa 只列里面的名字和权限，不解开。
#
# 查四样：
#   1. 配件证书：名叫 AccessoryIdentity 的目录（不管在第几层、空不空）；名叫 certificate.p7b、leaf.cer、private.x963
#      的文件；以 .p7b、.x963 结尾的文件（换了名字的）。给的是目录时另看内容：正好 97 字节、以 0x04 开头的文件
#      （配件私钥就是这个样子，改了名字也认得出）。
#   2. 签名的描述文件 embedded.mobileprovision：里面有打包人的账号、团队号和设备标识，公开发的包不该带。
#      「不带证书、别人拿去自己签」的包本来就没有它；带着它，说明拿成了给自己手机签的那一份。
#   3. 权限：CastLink.app 这个目录和它里面的，有没有别的用户读不了的（目录还要进得去）。出过的事：在
#      umask 077 下打的包，CastLink.app 是 0700、里面的文件 0600；照包里的权限放的那种装法（TrollStore 一类）
#      装上之后，App 以自己的身份进不了安装包、读不到 Info.plist，在 iOS 16.6 上一启动就闪退。
#      只看 .app 和它里面的：外面那几层（Payload、放它的目录）的权限不跟着装到手机上。符号链接不算（它自己的
#      权限不起作用）。zip 里不是在 Unix 上打的条目没记权限，没有可查的，照实说；只记了权限那几位、没记种类的条目
#      （清单里头一个字符是问号）照名字认种类，照样查。头 8 处列出名字，多的只报个数。
#   4. 没查成、没查全：给的路径读不了、既不是目录也不是 zip；里面一个文件都没有（多半是路径指错了地方）；
#      里面有读不进去的目录、读不了的 97 字节文件；zip 里各条目的权限列不出来。说清楚是哪一处，不当成
#      「没查出东西」。
# 只打印名字（相对路径）、权限和问题的种类，不打印任何文件的内容。
#
# 退出码：查全了、没查出东西 0；查出来了 1；路径不对、读不了、没有东西可查、没查全、缺 unzip 是 2
#   （没查全而又没查出证书和描述文件的是 2：查的人自己都读不进去的地方，先放开再查）。

set -u

if [ $# -ne 1 ] || [ -z "$1" ]; then
    echo "用法：Tools/xcode/check-release-package.sh <CastLink.app | CastLink.ipa | 目录>"
    exit 2
fi
package="${1%/}"
found=0
unread=0
files=0
# 权限：别的用户读不了的有几处；看过权限的（在 .app 里、记着权限的）有几处。
closed=0
judged=0
closed_named=8

report() {
    echo "error: 发布前检查：$1"
    found=1
}
# 有一处没看到：这一遍不能说「没查出东西」。
skipped() {
    echo "error: 发布前检查：$1"
    unread=1
}

# 这个名字（包里的相对路径，或者给的那个目录自己的名字）是不是 .app 或者在 .app 里面。不分大小写。
in_app() {
    case "/$(printf '%s' "${1%/}" | tr '[:upper:]' '[:lower:]')/" in
    *.app/*) return 0 ;;
    esac
    return 1
}

# .app 里的一个目录或文件，权限是 `ls -l` 那样的十个字符（drwxr-xr-x）：别的用户读不读得了——倒数第三个是 r；
# 目录还要进得去——最后一个是 x（或者带粘着位的 t）。符号链接、别的种类不看。
check_mode() {
    local name="${1%/}" mode="$2" open=1
    case "$mode" in
    d????????? | -?????????) ;;
    *) return ;;
    esac
    judged=$((judged + 1))
    case "$mode" in
    ???????r??) ;;
    *) open=0 ;;
    esac
    case "$mode" in
    d????????[!xt]) open=0 ;;
    esac
    [ "$open" -eq 0 ] || return
    closed=$((closed + 1))
    if [ "$closed" -le "$closed_named" ]; then
        echo "error: 发布前检查：包里有别的用户读不了的（目录还要进得去）：${name}（${mode}）"
    fi
}

# 一个名字（包里的相对路径）犯不犯忌。比的时候不分大小写（`.P7B`、`accessoryidentity/` 这种绕不过去）；
# 打出来的还是原来的名字。
check_name() {
    local path="${1%/}" lower base
    lower=$(printf '%s' "$path" | tr '[:upper:]' '[:lower:]')
    base="${lower##*/}"
    case "/$lower/" in
    */accessoryidentity/*) report "包里有配件证书的目录：${path}" && return ;;
    esac
    case "$base" in
    certificate.p7b | leaf.cer | private.x963 | *.p7b | *.x963) report "包里有配件证书的文件：${path}" ;;
    embedded.mobileprovision) report "包里有签名的描述文件（里面有打包人的账号、团队号和设备标识）：${path}" ;;
    esac
}

if [ -d "$package" ]; then
    # 读不进去的目录（没有权限之类）：里面有什么没看到。find 的报错下面都丢掉了，所以先一个个目录看过去——
    # 读不进去的那个目录，它的上一层是列得出来的。
    while IFS= read -r -d '' directory; do
        if [ ! -r "$directory" ] || [ ! -x "$directory" ]; then
            if [ "$directory" = "$package" ]; then
                skipped "这个目录读不进去，里面有什么没法查。"
            else
                skipped "包里有一个目录读不进去，里面有什么没有查：${directory#"$package"/}"
            fi
        fi
    done < <(find "$package" -type d -print0 2> /dev/null)
    # 别的缘故让 find 没走完的，上面那一圈说不出是哪里，也算没查全。
    if [ "$unread" -eq 0 ] && ! find "$package" -mindepth 1 > /dev/null 2>&1; then
        skipped "${package} 里有地方没走到，说不出查全了。"
    fi
    while IFS= read -r -d '' path; do
        check_name "${path#"$package"/}"
        [ -f "$path" ] && files=$((files + 1))
    done < <(find "$package" -mindepth 1 -print0 2> /dev/null)
    # 换了名字的私钥：正好 97 字节、头一个字节是 0x04。只看这一个字节。
    while IFS= read -r -d '' path; do
        relative="${path#"$package"/}"
        case "/$(printf '%s' "$relative" | tr '[:upper:]' '[:lower:]')" in
        */accessoryidentity/* | *.x963 | *.p7b) continue ;;
        esac
        if [ ! -r "$path" ]; then
            skipped "包里有一个 97 字节的文件读不了，看不出是不是配件私钥：${relative}"
            continue
        fi
        if [ "$(head -c 1 "$path" 2> /dev/null | od -An -tx1 | tr -d ' \n')" = "04" ]; then
            report "包里有一个样子像配件私钥的文件（97 字节、以 0x04 开头）：${relative}"
        fi
    done < <(find "$package" -type f -size 97c -print0 2> /dev/null)
    # 权限：给的这个目录自己（它就是 .app 的时候）和里面的目录、文件。认在不在 .app 里时带上它自己的名字——
    # 它真正的名字：人站在 CastLink.app 里面给的是「.」、从里面绕回来给的是「…/..」，那串字的最后一截都不是它。
    # 进不去的目录问不出真名（下面也走不进去，已经算「没查全」），照给的那串字的最后一截。
    top=$(CDPATH='' cd -- "$package" 2> /dev/null && pwd -P) || top="$package"
    top="${top##*/}"
    while IFS= read -r -d '' path; do
        if [ "$path" = "$package" ]; then
            shown="$top"
            in_app "$top" || continue
        else
            shown="${path#"$package"/}"
            in_app "$top/$shown" || continue
        fi
        check_mode "$shown" "$(ls -ld -- "$path" 2> /dev/null | head -1 | cut -c1-10)"
    done < <(find "$package" \( -type d -o -type f \) -print0 2> /dev/null)
elif [ -f "$package" ]; then
    command -v unzip > /dev/null 2>&1 || {
        echo "error: 发布前检查：这台机器上没有 unzip，没法看 ${package} 里面有什么。"
        exit 2
    }
    if ! names=$(unzip -Z1 "$package" 2> /dev/null); then
        echo "error: 发布前检查：${package} 不是目录，也不是读得出的 zip（.ipa）。"
        exit 2
    fi
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        check_name "$name"
        case "$name" in */) ;; *) files=$((files + 1)) ;; esac
    done <<< "$names"
    # 权限：zip 的清单里一条一行，头一栏是权限、第三栏是在哪种系统上打的（unx 才记着权限）。和上面那一份名字
    # 是同一个次序，一条对一条；条数对不上（名字里有换行之类）就是没列出来，不当成查过了。
    modes=$(unzip -Z "$package" 2> /dev/null |
        awk '$2 ~ /^[0-9]+\.[0-9]+$/ && length($3) == 3 && NF >= 9 { print ($3 == "unx" ? $1 : "?") }')
    if [ "$(printf '%s\n' "$modes" | grep -c .)" -ne "$(printf '%s\n' "$names" | grep -c .)" ]; then
        skipped "${package} 里各条目的权限列不出来，权限这一样没有查。"
    else
        while IFS= read -r mode <&3 && IFS= read -r name <&4; do
            # 有的打包程序只记权限那几位、不记种类（清单里头一个字符是问号）：装的时候照样按那几位放。种类看
            # 名字——以斜杠结尾的是目录，别的当文件。
            case "$mode" in
            \?[r-]????????)
                case "$name" in
                */) mode="d${mode#?}" ;;
                *) mode="-${mode#?}" ;;
                esac
                ;;
            esac
            in_app "$name" && check_mode "$name" "$mode"
        done 3<<< "$modes" 4<<< "$names"
    fi
else
    echo "error: 发布前检查：找不到 ${package}。"
    exit 2
fi

# 一个文件都没有：多半是路径指错了地方（空目录、只有空目录的一层壳）。什么都没查，不说「没查出东西」。
if [ "$found" -eq 0 ] && [ "$unread" -eq 0 ] && [ "$files" -eq 0 ]; then
    echo "error: 发布前检查：${package} 里一个文件都没有，没有东西可查（路径是不是指错了地方？）。"
    exit 2
fi
if [ "$closed" -ne 0 ]; then
    if [ "$closed" -gt "$closed_named" ]; then
        echo "error: 发布前检查：别的用户读不了的一共 ${closed} 处，上面列的是头 ${closed_named} 处。"
    fi
    echo "error: 发布前检查：这个包照包里的权限装到手机上（TrollStore 一类的装法）之后，App 进不了自己的安装包，一启动就闪退。多半是在严的 umask（077）下打的包。把权限放开再重新打包：chmod -R u+rwX,go+rX <CastLink.app>。"
fi
if [ "$found" -ne 0 ]; then
    echo "error: 发布前检查：这个包不能发布。公开发的是不签名、不带配件证书的那一份（CASTLINK_EMBED_IDENTITY=NO、不签名打出来的），不是给自己手机装的那一份。"
    exit 1
fi
if [ "$unread" -ne 0 ]; then
    echo "error: 发布前检查：${package} 没有查全，不能当成「没查出东西」。把读不进去的地方放开（或者换一份读得全的包）再查。"
    exit 2
fi
[ "$closed" -eq 0 ] || exit 1
if [ "$judged" -gt 0 ]; then
    echo "发布前检查：${package} 里没有配件证书，也没有签名的描述文件；.app 里的 ${judged} 处别的用户都读得到。"
else
    echo "发布前检查：${package} 里没有配件证书，也没有签名的描述文件。权限没有可查的：这里面没有 .app，或者这个 zip 没记权限（装的时候由装的那一头定）。"
fi
# [裁:CarPlay同机 结束]
