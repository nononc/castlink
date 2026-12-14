# [裁:CarPlay同机 开始]
"""Tools/xcode/check-release-package.sh：发布之前查安装包里有没有配件证书、签名的描述文件，
CastLink.app 里有没有别的用户读不了的东西。

拿临时目录里现造的假安装包跑（目录的和 zip 的各一种）。假的「私钥」是 97 个按公式填的字节，没有一个字节来自真证书。
权限那一样出过事：在 umask 077 下打的包，CastLink.app 是 0700、里面的文件 0600；照包里的权限放的那种装法
（TrollStore 一类）装上之后，App 读不到自己的 Info.plist，在 iOS 16.6 上一启动就闪退。
跑法：python3 -B -m unittest discover -s Tools/xcode/tests
"""

import os
import shutil
import subprocess
import tempfile
import unittest
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.normpath(os.path.join(HERE, "..", "check-release-package.sh"))
FAKE_KEY = bytes([0x04]) + bytes((index * 7 + 3) % 256 for index in range(96))


class CheckReleasePackage(unittest.TestCase):
    def setUp(self):
        # 假安装包里的权限照平常的 umask 来（目录 755、文件 644）：跑用例的人自己的 umask 再严，这里也一样。
        self.addCleanup(os.umask, os.umask(0o022))
        self.scratch = tempfile.mkdtemp(prefix="release-check-")
        self.addCleanup(shutil.rmtree, self.scratch, True)
        self.app = os.path.join(self.scratch, "Payload", "CastLink.app")
        os.makedirs(os.path.join(self.app, "Frameworks"))
        self.put("Info.plist", b"<plist/>")
        self.put("CastLink", b"\xcf\xfa\xed\xfe" + bytes(200))
        self.put("Frameworks/libswiftCore.dylib", bytes(97))

    def put(self, relative, content):
        path = os.path.join(self.app, relative)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "wb") as handle:
            handle.write(content)

    def check(self, path, cwd=None):
        done = subprocess.run([SCRIPT, path], capture_output=True, timeout=60, cwd=cwd)
        return done.returncode, done.stdout.decode("utf-8", "replace") + done.stderr.decode("utf-8", "replace")

    def zipped(self, folders=False):
        """打成安装包归档。`folders`：目录自己也各占一条（`zip -r` 打出来的就是这样，目录的权限记在它那一条上）。"""
        archive = os.path.join(self.scratch, "CastLink.ipa")
        with zipfile.ZipFile(archive, "w", zipfile.ZIP_DEFLATED) as bundle:
            for folder, _, names in os.walk(os.path.join(self.scratch, "Payload")):
                if folders:
                    bundle.write(folder, os.path.relpath(folder, self.scratch) + "/")
                for name in names:
                    full = os.path.join(folder, name)
                    bundle.write(full, os.path.relpath(full, self.scratch))
        return archive

    def both(self):
        """同一个假安装包，目录的样子和 .ipa 的样子各查一遍。"""
        return [("目录", self.check(self.app)), ("ipa", self.check(self.zipped()))]

    def test_a_package_without_any_of_it_passes(self):
        for kind, (code, said) in self.both():
            self.assertEqual(code, 0, (kind, said))
            self.assertIn("没有配件证书", said)
        # 外面再套一层（Payload、.xcarchive）也一样。
        self.assertEqual(self.check(self.scratch)[0], 0)
        self.assertEqual(self.check(self.app + "/")[0], 0, "路径末尾带斜杠")

    def test_the_identity_directory_is_refused_wherever_it_is(self):
        self.put("AccessoryIdentity/certificate.p7b", b"chain")
        self.put("AccessoryIdentity/leaf.cer", b"leaf")
        self.put("AccessoryIdentity/private.x963", FAKE_KEY)
        for kind, (code, said) in self.both():
            self.assertEqual(code, 1, (kind, said))
            self.assertIn("AccessoryIdentity", said)
            self.assertIn("不能发布", said)
            self.assertIn("CASTLINK_EMBED_IDENTITY=NO", said)
        code, said = self.check(self.scratch)
        self.assertEqual(code, 1, "从 Payload 外面那一层查也查得到：" + said)

    def test_an_empty_identity_directory_is_refused_too(self):
        os.makedirs(os.path.join(self.app, "AccessoryIdentity"))
        code, said = self.check(self.app)
        self.assertEqual(code, 1, said)

    def test_identity_files_under_other_names_or_places_are_refused(self):
        for relative, content in [
            ("private.x963", FAKE_KEY), ("Resources/my-key.x963", b"x"), ("chain.p7b", b"x"),
            ("certificate.p7b", b"x"), ("Resources/leaf.cer", b"x"),
        ]:
            with self.subTest(relative):
                self.put(relative, content)
                for kind, (code, said) in self.both():
                    self.assertEqual(code, 1, (kind, said))
                    self.assertIn(os.path.basename(relative), said)
                os.remove(os.path.join(self.app, relative))
                self.assertEqual(self.check(self.app)[0], 0, "拿掉之后又过了")

    def test_upper_and_lower_case_make_no_difference(self):
        for relative in [
            "K.X963", "Resources/CHAIN.P7B", "accessoryidentity/readme.txt", "ACCESSORYIDENTITY/x",
            "Embedded.MobileProvision", "LEAF.CER",
        ]:
            with self.subTest(relative):
                self.put(relative, b"x")
                for kind, (code, said) in self.both():
                    self.assertEqual(code, 1, (kind, said))
                    self.assertIn(relative, said, "打出来的是原来的名字")
                shutil.rmtree(os.path.join(self.app, relative.split("/")[0]), ignore_errors=True)
                if os.path.isfile(os.path.join(self.app, relative)):
                    os.remove(os.path.join(self.app, relative))
                self.assertEqual(self.check(self.app)[0], 0, "拿掉之后又过了")

    def test_a_renamed_private_key_is_recognised_by_its_shape_in_a_directory(self):
        self.put("Resources/data.bin", FAKE_KEY)
        code, said = self.check(self.app)
        self.assertEqual(code, 1, said)
        self.assertIn("Resources/data.bin", said)
        self.assertIn("97 字节", said)
        # 同样 97 字节、不是 0x04 开头的不算（setUp 里那个 dylib 就是）；长一个字节的也不算。
        self.put("Resources/data.bin", FAKE_KEY + b"\x00")
        self.assertEqual(self.check(self.app)[0], 0)

    def test_a_signed_build_is_refused_for_its_provisioning_profile(self):
        self.put("embedded.mobileprovision", b"<profile/>")
        for kind, (code, said) in self.both():
            self.assertEqual(code, 1, (kind, said))
            self.assertIn("embedded.mobileprovision", said)
            self.assertIn("描述文件", said)
            # 说清为什么拦、该拿哪一份。
            self.assertIn("账号", said)
            self.assertIn("不是给自己手机装的那一份", said)

    def test_what_it_says_never_includes_file_contents(self):
        secret = b"TOP-SECRET-CHAIN-BYTES"
        self.put("AccessoryIdentity/certificate.p7b", secret)
        self.put("AccessoryIdentity/private.x963", FAKE_KEY)
        for kind, (code, said) in self.both():
            self.assertEqual(code, 1)
            self.assertNotIn(secret.decode(), said, kind)
            self.assertNotIn(FAKE_KEY[1:9].hex(), said.replace(" ", ""), kind)

    def test_a_path_it_cannot_look_into_is_an_error_not_a_pass(self):
        code, said = self.check(os.path.join(self.scratch, "没有这个包.ipa"))
        self.assertEqual(code, 2, said)
        not_a_zip = os.path.join(self.scratch, "CastLink.ipa")
        with open(not_a_zip, "wb") as handle:
            handle.write(b"this is not a zip")
        code, said = self.check(not_a_zip)
        self.assertEqual(code, 2, said)
        self.assertEqual(subprocess.run([SCRIPT], capture_output=True).returncode, 2, "没给路径")
        self.assertEqual(subprocess.run([SCRIPT, ""], capture_output=True).returncode, 2, "给了空的路径")

    def test_a_place_with_no_files_in_it_is_an_error_not_a_pass(self):
        # 路径指错了地方（一个空目录）：什么都没查，不能说「里面没有配件证书」。
        wrong = os.path.join(self.scratch, "指错了的地方")
        os.makedirs(wrong)
        code, said = self.check(wrong)
        self.assertEqual(code, 2, said)
        self.assertIn("一个文件都没有", said)
        self.assertNotIn("没有配件证书", said)
        # 只有空目录、没有一个文件的也一样；目录的样子和 zip 的样子都算。
        os.makedirs(os.path.join(wrong, "Payload", "CastLink.app"))
        code, said = self.check(wrong)
        self.assertEqual(code, 2, said)
        archive = os.path.join(self.scratch, "empty-folders.zip")
        with zipfile.ZipFile(archive, "w") as bundle:
            bundle.writestr("Payload/", b"")
            bundle.writestr("Payload/CastLink.app/", b"")
        code, said = self.check(archive)
        self.assertEqual(code, 2, said)
        self.assertNotIn("没有配件证书", said)
        # 空的证书目录本身就是查出来的东西（1），不是「没有东西可查」。
        os.makedirs(os.path.join(wrong, "AccessoryIdentity"))
        self.assertEqual(self.check(wrong)[0], 1)

    def locked(self, relative):
        """把包里的一个目录或文件变成读不进去的（用例收场时放开，好让临时目录删得掉）。"""
        path = os.path.join(self.app, relative)
        mode = os.stat(path).st_mode
        os.chmod(path, 0)
        self.addCleanup(os.chmod, path, mode)
        return path, mode

    @unittest.skipIf(os.geteuid() == 0, "root 什么都读得进去，摆不出读不进去的情形")
    def test_a_folder_it_cannot_read_is_an_error_not_a_pass(self):
        self.put("Hidden/data.bin", FAKE_KEY)
        hidden, mode = self.locked("Hidden")
        code, said = self.check(self.app)
        self.assertEqual(code, 2, said)
        self.assertIn("读不进去", said)
        self.assertIn("Hidden", said)
        self.assertIn("没有查全", said)
        self.assertNotIn("没有配件证书", said)
        # 列得出名字、进不去的（只有读的权限）也一样。
        os.chmod(hidden, 0o400)
        code, said = self.check(self.app)
        self.assertEqual(code, 2, said)
        # 放开之后，里面那个样子像私钥的查得到。
        os.chmod(hidden, mode)
        code, said = self.check(self.app)
        self.assertEqual(code, 1, said)
        self.assertIn("Hidden/data.bin", said)

    @unittest.skipIf(os.geteuid() == 0, "root 什么都读得进去，摆不出读不进去的情形")
    def test_a_key_sized_file_it_cannot_read_is_an_error_not_a_pass(self):
        # 97 字节的文件要看头一个字节才知道是不是私钥；读不了就是没看，不能当成不是。
        self.put("Resources/data.bin", FAKE_KEY)
        self.locked("Resources/data.bin")
        code, said = self.check(self.app)
        self.assertEqual(code, 2, said)
        self.assertIn("Resources/data.bin", said)
        self.assertNotIn("没有配件证书", said)
        self.assertNotIn(FAKE_KEY[1:9].hex(), said.replace(" ", ""))

    @unittest.skipIf(os.geteuid() == 0, "root 什么都读得进去，摆不出读不进去的情形")
    def test_what_was_found_still_refuses_when_part_could_not_be_read(self):
        self.put("embedded.mobileprovision", b"<profile/>")
        self.put("Hidden/x", b"x")
        self.locked("Hidden")
        code, said = self.check(self.app)
        self.assertEqual(code, 1, said)
        self.assertIn("描述文件", said)
        self.assertIn("Hidden", said, "没查到的那一截也说出来")

    @unittest.skipIf(os.geteuid() == 0, "root 什么都读得进去，摆不出读不进去的情形")
    def test_the_package_folder_itself_being_unreadable_is_an_error(self):
        os.chmod(self.app, 0)
        self.addCleanup(os.chmod, self.app, 0o700)
        code, said = self.check(self.app)
        self.assertEqual(code, 2, said)
        self.assertNotIn("没有配件证书", said)

    # MARK: 包里的权限

    def close_like_umask_077(self):
        """在 umask 077 下打出来的样子：CastLink.app 和里面的目录 0700，文件 0600（主程序 0700）。"""
        for folder, _, names in os.walk(self.app):
            os.chmod(folder, 0o700)
            for name in names:
                os.chmod(os.path.join(folder, name), 0o700 if name == "CastLink" else 0o600)

    def test_a_package_only_its_builder_can_read_is_refused(self):
        self.close_like_umask_077()
        for kind, (code, said) in [
            ("目录", self.check(self.app)), ("外面套一层", self.check(self.scratch)),
            ("ipa", self.check(self.zipped(folders=True))), ("ipa，目录不占条目", self.check(self.zipped())),
        ]:
            self.assertEqual(code, 1, (kind, said))
            self.assertIn("别的用户读不了", said, kind)
            self.assertIn("Info.plist（-rw-------）", said, kind)
            # 说清装上之后会怎样、怎么改。
            self.assertIn("一启动就闪退", said, kind)
            self.assertIn("chmod -R u+rwX,go+rX", said, kind)
            self.assertNotIn("没有配件证书", said, kind)
            self.assertNotIn("不带配件证书的那一份", said, "不是证书的事，不说证书那一句：" + kind)

    def test_the_app_folder_alone_being_closed_is_refused(self):
        # 出事的那一种装法装完会把 .app 里面的改成 644 / 755，.app 这个目录自己不改：只有它是 0700 也一样进不去。
        os.chmod(self.app, 0o700)
        for kind, (code, said) in [
            ("目录", self.check(self.app)), ("外面套一层", self.check(self.scratch)),
            ("ipa", self.check(self.zipped(folders=True))),
        ]:
            self.assertEqual(code, 1, (kind, said))
            self.assertIn("CastLink.app（drwx------）", said, kind)
            self.assertNotIn("Info.plist", said, kind)

    def test_the_app_folder_given_by_a_path_that_does_not_end_in_its_name_is_still_judged(self):
        # 人就站在 CastLink.app 里面、给的是「.」；或者从里面绕回来（CastLink.app/Frameworks/..）：认 .app 认的是
        # 这个目录真正的名字，不是给的那串字的最后一截——不然这样给的包权限一处都没看，还说「没有可查的」。
        self.close_like_umask_077()
        for given, cwd in ((".", self.app), (os.path.join(self.app, "Frameworks", ".."), None)):
            code, said = self.check(given, cwd=cwd)
            self.assertEqual(code, 1, (given, said))
            self.assertIn("CastLink.app（drwx------）", said, given)
            self.assertIn("Info.plist（-rw-------）", said, given)
        os.chmod(self.app, 0o755)
        for folder, _, names in os.walk(self.app):
            os.chmod(folder, 0o755)
            for name in names:
                os.chmod(os.path.join(folder, name), 0o644)
        code, said = self.check(".", cwd=self.app)
        self.assertEqual(code, 0, said)
        self.assertIn("别的用户都读得到", said)

    def test_a_folder_others_can_list_but_not_enter_is_refused(self):
        os.chmod(os.path.join(self.app, "Frameworks"), 0o744)
        for kind, (code, said) in [("目录", self.check(self.app)), ("ipa", self.check(self.zipped(folders=True)))]:
            self.assertEqual(code, 1, (kind, said))
            self.assertIn("Frameworks（drwxr--r--）", said, kind)

    def test_what_wraps_the_app_is_not_judged(self):
        # 装到手机上的是 CastLink.app 和它里面的；外面那几层（Payload、放它的临时目录）的权限不跟着走。
        os.chmod(os.path.join(self.scratch, "Payload"), 0o700)
        for kind, (code, said) in [
            ("外面套一层", self.check(self.scratch)), ("ipa", self.check(self.zipped(folders=True))),
        ]:
            self.assertEqual(code, 0, (kind, said))
            self.assertIn("别的用户都读得到", said, kind)

    def test_many_closed_entries_are_counted_and_only_the_first_few_named(self):
        for index in range(12):
            self.put(f"Resources/{index:02}.dat", b"x")
            os.chmod(os.path.join(self.app, f"Resources/{index:02}.dat"), 0o600)
        for kind, (code, said) in self.both():
            self.assertEqual(code, 1, (kind, said))
            self.assertEqual(said.count(".dat（-rw-------）"), 8, (kind, said))
            self.assertIn("一共 12 处", said, kind)

    def test_a_certificate_in_a_closed_package_is_still_the_reason_given(self):
        self.put("AccessoryIdentity/private.x963", FAKE_KEY)
        self.close_like_umask_077()
        for kind, (code, said) in [("目录", self.check(self.app)), ("ipa", self.check(self.zipped(folders=True)))]:
            self.assertEqual(code, 1, (kind, said))
            self.assertIn("AccessoryIdentity", said, kind)
            self.assertIn("不带配件证书的那一份", said, kind)
            self.assertIn("别的用户读不了", said, "两样都说：" + kind)

    def test_a_zip_that_records_no_permissions_is_not_refused_for_them(self):
        # 不是在 Unix 上打的 zip 不记权限：装的时候由装的那一头定，这里没有可查的，照实说。
        archive = os.path.join(self.scratch, "from-elsewhere-CastLink.ipa")
        with zipfile.ZipFile(archive, "w") as bundle:
            for name in ("Payload/CastLink.app/Info.plist", "Payload/CastLink.app/CastLink"):
                entry = zipfile.ZipInfo(name)
                entry.create_system = 0
                entry.external_attr = 0
                bundle.writestr(entry, b"x")
        code, said = self.check(archive)
        self.assertEqual(code, 0, said)
        self.assertIn("没有配件证书", said)
        self.assertIn("没记权限", said)
        self.assertNotIn("别的用户都读得到", said)

    def test_a_package_that_passes_says_the_permissions_were_looked_at(self):
        for kind, (code, said) in self.both() + [("归档，目录占条目", self.check(self.zipped(folders=True)))]:
            self.assertEqual(code, 0, (kind, said))
            self.assertIn("别的用户都读得到", said, kind)

    # MARK: 权限那一样的边角

    def archive_of(self, entries, name="made-CastLink.ipa"):
        """照给的权限现造一个 zip：`entries` 是（名字，八进制权限连同种类位，或者 None 表示不记权限）。"""
        archive = os.path.join(self.scratch, name)
        with zipfile.ZipFile(archive, "w") as bundle:
            for entry_name, mode in entries:
                entry = zipfile.ZipInfo(entry_name)
                if mode is None:
                    entry.create_system = 0
                    entry.external_attr = 0
                else:
                    entry.create_system = 3
                    entry.external_attr = mode << 16
                bundle.writestr(entry, b"" if entry_name.endswith("/") else b"x")
        return archive

    def test_each_permission_shape_in_a_zip_is_judged_by_what_others_can_do(self):
        folder, plain = 0o040000, 0o100000
        shapes = [
            # 文件：别的用户读得了就行，组读不读得了不管。
            ("Payload/CastLink.app/open.txt", plain | 0o644, None),
            ("Payload/CastLink.app/others-only.txt", plain | 0o604, None),
            ("Payload/CastLink.app/group-only.txt", plain | 0o640, "group-only.txt（-rw-r-----）"),
            ("Payload/CastLink.app/write-only.txt", plain | 0o602, "write-only.txt（-rw-----w-）"),
            ("Payload/CastLink.app/setuid", plain | 0o4755, None),
            # 目录：读得了还要进得去。
            ("Payload/CastLink.app/Open/", folder | 0o755, None),
            ("Payload/CastLink.app/ListOnly/", folder | 0o754, "ListOnly（drwxr-xr--）"),
            ("Payload/CastLink.app/EnterOnly/", folder | 0o751, "EnterOnly（drwxr-x--x）"),
            ("Payload/CastLink.app/Sticky/", folder | 0o1755, None),
            ("Payload/CastLink.app/StickyNoEnter/", folder | 0o1754, "StickyNoEnter（drwxr-xr-T）"),
        ]
        for name, mode, complaint in shapes:
            with self.subTest(name):
                archive = self.archive_of(
                    [("Payload/CastLink.app/", folder | 0o755), ("Payload/CastLink.app/Info.plist", plain | 0o644),
                     (name, mode)])
                code, said = self.check(archive)
                if complaint is None:
                    self.assertEqual(code, 0, said)
                    self.assertIn(".app 里的 3 处别的用户都读得到", said)
                else:
                    self.assertEqual(code, 1, said)
                    self.assertIn(complaint, said)
                    self.assertEqual(said.count("别的用户读不了的（目录还要进得去）"), 1, "只说这一处：" + said)

    def test_each_permission_shape_on_disk_is_judged_the_same_way(self):
        cases = [
            ("Resources/open.txt", 0o644, None), ("Resources/others-only.txt", 0o604, None),
            ("Resources/group-only.txt", 0o640, "Resources/group-only.txt（-rw-r-----）"),
            ("Open", 0o755, None), ("ListOnly", 0o754, "ListOnly（drwxr-xr--）"),
            ("EnterOnly", 0o751, "EnterOnly（drwxr-x--x）"), ("Sticky", 0o1755, None),
            ("StickyNoEnter", 0o1754, "StickyNoEnter（drwxr-xr-T）"),
        ]
        for relative, mode, complaint in cases:
            with self.subTest(relative):
                path = os.path.join(self.app, relative)
                if "." in os.path.basename(relative):
                    self.put(relative, b"x")
                else:
                    os.makedirs(path)
                os.chmod(path, mode)
                code, said = self.check(self.app)
                os.chmod(path, 0o755)
                shutil.rmtree(path) if os.path.isdir(path) else os.remove(path)
                if complaint is None:
                    self.assertEqual(code, 0, said)
                else:
                    self.assertEqual(code, 1, said)
                    self.assertIn(complaint, said)

    def test_zip_entries_that_carry_permissions_but_not_their_kind_are_still_judged(self):
        # 有的打包程序只记权限那几位、不记「这是文件还是目录」（清单里头一个字符是问号）：装的时候照样按那几位放，
        # 0600 的照样读不了。种类看名字：以斜杠结尾的是目录。
        archive = self.archive_of([
            ("Payload/CastLink.app/", 0o700), ("Payload/CastLink.app/Info.plist", 0o600),
            ("Payload/CastLink.app/CastLink", 0o755),
        ])
        code, said = self.check(archive)
        self.assertEqual(code, 1, said)
        self.assertIn("Payload/CastLink.app（", said)
        self.assertIn("Payload/CastLink.app/Info.plist（", said)
        self.assertNotIn("CastLink.app/CastLink（", said)
        self.assertEqual(said.count("别的用户读不了的（目录还要进得去）"), 2, said)
        # 都放开的同一种 zip 过得了，看过的有三处。
        archive = self.archive_of([
            ("Payload/CastLink.app/", 0o755), ("Payload/CastLink.app/Info.plist", 0o644),
            ("Payload/CastLink.app/CastLink", 0o755),
        ], name="open-CastLink.ipa")
        code, said = self.check(archive)
        self.assertEqual(code, 0, said)
        self.assertIn(".app 里的 3 处别的用户都读得到", said)
        # 这样的目录光能列、进不去的也算。
        archive = self.archive_of([
            ("Payload/CastLink.app/", 0o755), ("Payload/CastLink.app/Frameworks/", 0o754),
            ("Payload/CastLink.app/Info.plist", 0o644),
        ], name="list-only-CastLink.ipa")
        code, said = self.check(archive)
        self.assertEqual(code, 1, said)
        self.assertIn("Payload/CastLink.app/Frameworks（", said)

    def test_links_and_what_is_outside_the_app_in_a_zip_are_not_judged(self):
        link, folder, plain = 0o120000, 0o040000, 0o100000
        archive = self.archive_of([
            ("Payload/", folder | 0o700), ("Payload/notes.txt", plain | 0o600),
            ("Payload/CastLink.app/", folder | 0o755), ("Payload/CastLink.app/Info.plist", plain | 0o644),
            ("Payload/CastLink.app/link", link | 0o700), ("Symbols/", folder | 0o700),
        ])
        code, said = self.check(archive)
        self.assertEqual(code, 0, said)
        self.assertIn(".app 里的 2 处别的用户都读得到", said)

    def test_a_link_on_disk_is_not_judged_and_not_followed(self):
        # 链接自己的权限不起作用；它指到 .app 外面一个读不了的文件也不算包里的。
        outside = os.path.join(self.scratch, "outside.txt")
        with open(outside, "wb") as handle:
            handle.write(b"x")
        os.chmod(outside, 0o600)
        os.symlink(outside, os.path.join(self.app, "link.txt"))
        os.symlink(self.scratch, os.path.join(self.app, "up"))
        code, said = self.check(self.app)
        self.assertEqual(code, 0, said)
        self.assertIn(".app 里的 5 处别的用户都读得到", said)

    def test_the_app_is_recognised_whatever_its_case_wherever_it_sits_and_whatever_is_in_its_name(self):
        self.close_like_umask_077()
        archive_root = os.path.join(self.scratch, "带 空格的 归档.xcarchive", "Products", "Applications")
        os.makedirs(archive_root)
        shutil.move(self.app, os.path.join(archive_root, "My Cast.APP"))
        for given in (os.path.join(self.scratch, "带 空格的 归档.xcarchive"), os.path.join(archive_root, "My Cast.APP")):
            code, said = self.check(given)
            self.assertEqual(code, 1, (given, said))
            self.assertIn("My Cast.APP（drwx------）", said)
            self.assertIn("My Cast.APP/Info.plist（-rw-------）" if given.endswith("xcarchive") else "Info.plist（-rw-------）", said)

    def test_a_folder_without_an_app_in_it_has_no_permissions_to_judge(self):
        loose = os.path.join(self.scratch, "loose")
        os.makedirs(loose)
        path = os.path.join(loose, "notes.txt")
        with open(path, "wb") as handle:
            handle.write(b"x")
        os.chmod(path, 0o600)
        code, said = self.check(loose)
        self.assertEqual(code, 0, said)
        self.assertIn("权限没有可查的", said)
        self.assertNotIn("别的用户都读得到", said)

    def test_the_count_line_appears_only_past_the_named_few(self):
        for count, counted in ((8, False), (9, True)):
            with self.subTest(count):
                for index in range(count):
                    self.put(f"Resources/{index:02}.dat", b"x")
                    os.chmod(os.path.join(self.app, f"Resources/{index:02}.dat"), 0o600)
                for kind, (code, said) in self.both():
                    self.assertEqual(code, 1, (kind, said))
                    self.assertEqual(said.count(".dat（-rw-------）"), 8, (kind, said))
                    self.assertEqual(f"一共 {count} 处" in said, counted, (kind, said))
                shutil.rmtree(os.path.join(self.app, "Resources"))

    def test_the_passing_line_counts_what_was_looked_at(self):
        # setUp 造的包：.app 自己、Frameworks、三个文件。给 .app 时连它自己五处；zip 里目录不占条目时只有三个文件。
        code, said = self.check(self.app)
        self.assertIn(".app 里的 5 处别的用户都读得到", said)
        code, said = self.check(self.zipped())
        self.assertIn(".app 里的 3 处别的用户都读得到", said)
        code, said = self.check(self.zipped(folders=True))
        self.assertIn(".app 里的 5 处别的用户都读得到", said)

    @unittest.skipIf(shutil.which("zip") is None, "这台机器上没有 zip")
    def test_an_archive_made_by_the_zip_tool_under_a_closed_umask_is_refused(self):
        # 真的 zip 程序打出来的（发布的人用的就是它）：077 下建的目录、文件原样记进包里；链接照链接存，不算。
        for umask, expected in ((0o077, 1), (0o022, 0)):
            with self.subTest(oct(umask)):
                root = os.path.join(self.scratch, f"built-{umask:o}")
                previous = os.umask(umask)
                try:
                    app = os.path.join(root, "Payload", "CastLink.app")
                    os.makedirs(os.path.join(app, "zh-Hans.lproj"))
                    for relative in ("Info.plist", "CastLink", "zh-Hans.lproj/Localizable.strings", "a b.txt"):
                        with open(os.path.join(app, relative), "wb") as handle:
                            handle.write(b"x")
                    os.symlink("Info.plist", os.path.join(app, "link"))
                    archive = os.path.join(self.scratch, f"built-{umask:o}-CastLink.ipa")
                    subprocess.run(["zip", "-qry", archive, "Payload"], cwd=root, check=True)
                finally:
                    os.umask(previous)
                code, said = self.check(archive)
                self.assertEqual(code, expected, said)
                if expected:
                    self.assertIn("Payload/CastLink.app（drwx------）", said)
                    self.assertIn("Payload/CastLink.app/a b.txt（-rw-------）", said)
                    self.assertEqual(said.count("别的用户读不了的（目录还要进得去）"), 6, said)
                    self.assertNotIn("link", said)
                else:
                    self.assertIn(".app 里的 6 处别的用户都读得到", said)

    def tools_without(self, missing, fake=None):
        """一个只有这个脚本用得到的那几样程序的 PATH，少了 `missing`；`fake` 是拿来顶替它的脚本正文。"""
        tools = os.path.join(self.scratch, "tools")
        os.makedirs(tools, exist_ok=True)
        for name in ("find", "tr", "head", "od", "ls", "cut", "awk", "grep", "unzip", "bash", "env", "cat", "printf"):
            target = shutil.which(name)
            link = os.path.join(tools, name)
            if os.path.lexists(link):
                os.remove(link)
            if name == missing:
                if fake is not None:
                    with open(link, "w", encoding="utf-8") as handle:
                        handle.write(fake)
                    os.chmod(link, 0o755)
            elif target:
                os.symlink(target, link)
        return tools

    def test_without_unzip_an_archive_cannot_be_looked_into_and_that_is_said(self):
        archive = self.zipped()
        done = subprocess.run(
            ["/bin/bash", SCRIPT, archive], capture_output=True, timeout=60,
            env={"PATH": self.tools_without("unzip")})
        said = done.stdout.decode("utf-8", "replace")
        self.assertEqual(done.returncode, 2, said)
        self.assertIn("没有 unzip", said)
        self.assertNotIn("没有配件证书", said)
        # 给目录时用不到 unzip：照查。
        done = subprocess.run(
            ["/bin/bash", SCRIPT, self.app], capture_output=True, timeout=60,
            env={"PATH": self.tools_without("unzip")})
        self.assertEqual(done.returncode, 0, done.stdout.decode("utf-8", "replace"))

    def test_permissions_that_cannot_be_matched_to_the_names_are_an_unfinished_check(self):
        # 清单里的权限和名字对不上数（这里拿一个少报一条的假 unzip 摆出来）：权限这一样没查成，不当成查过了。
        fake = (
            "#!/bin/bash\n"
            'if [ "$1" = "-Z1" ]; then printf "%s\\n" "Payload/CastLink.app/Info.plist" "Payload/CastLink.app/CastLink"\n'
            'else echo "-rw-------  3.0 unx        8 bx stor 26-Dec-12 10:00 Payload/CastLink.app/Info.plist"; fi\n'
        )
        archive = self.zipped()
        done = subprocess.run(
            ["/bin/bash", SCRIPT, archive], capture_output=True, timeout=60,
            env={"PATH": self.tools_without("unzip", fake)})
        said = done.stdout.decode("utf-8", "replace")
        self.assertEqual(done.returncode, 2, said)
        self.assertIn("权限列不出来", said)
        self.assertIn("没有查全", said)
        self.assertNotIn("没有配件证书", said)
        # 多报一条的也一样对不上：照样是没查成，不拿前几条凑着查。
        fake = (
            "#!/bin/bash\n"
            'if [ "$1" = "-Z1" ]; then printf "%s\\n" "Payload/CastLink.app/Info.plist"\n'
            'else echo "-rw-r--r--  3.0 unx        8 bx stor 26-Dec-12 10:00 Payload/CastLink.app/Info.plist"\n'
            '  echo "-rw-------  3.0 unx        8 bx stor 26-Dec-12 10:00 Payload/CastLink.app/CastLink"; fi\n'
        )
        done = subprocess.run(
            ["/bin/bash", SCRIPT, archive], capture_output=True, timeout=60,
            env={"PATH": self.tools_without("unzip", fake)})
        said = done.stdout.decode("utf-8", "replace")
        self.assertEqual(done.returncode, 2, said)
        self.assertIn("权限列不出来", said)

    def test_a_walk_that_did_not_finish_for_some_other_reason_is_an_unfinished_check(self):
        # 目录都读得进去，可走这棵树的那一遍自己没走完（这里拿一个「再走一遍时报错」的假 find 摆出来）：说不出
        # 查全了，不当成没查出东西。
        real = shutil.which("find")
        fake = (
            "#!/bin/bash\n"
            f'"{real}" "$@"\n'
            "code=$?\n"
            'case " $* " in *" -print0 "*) exit $code ;; *" -mindepth 1 "*) exit 1 ;; esac\n'
            "exit $code\n"
        )
        done = subprocess.run(
            ["/bin/bash", SCRIPT, self.app], capture_output=True, timeout=60,
            env={"PATH": self.tools_without("find", fake)})
        said = done.stdout.decode("utf-8", "replace")
        self.assertEqual(done.returncode, 2, said)
        self.assertIn("有地方没走到", said)
        self.assertIn("没有查全", said)
        self.assertNotIn("没有配件证书", said)

    @unittest.skipIf(os.geteuid() == 0, "root 什么都读得进去，摆不出读不进去的情形")
    def test_a_closed_package_with_a_part_it_cannot_read_says_both_and_is_unfinished(self):
        self.close_like_umask_077()
        self.put("Hidden/x", b"x")
        self.locked("Hidden")
        code, said = self.check(self.app)
        self.assertEqual(code, 2, said)
        self.assertIn("读不进去", said)
        self.assertIn("别的用户读不了", said)
        self.assertIn("一启动就闪退", said)

    @unittest.skipIf(os.geteuid() == 0, "root 什么都读得进去，摆不出读不进去的情形")
    def test_a_folder_it_cannot_read_stays_an_unfinished_check_not_a_refusal(self):
        # 查的人自己都读不进去的目录：里面有什么没看到，是「没查全」（2），不因为它别的用户也读不了就变成 1。
        self.put("Hidden/x", b"x")
        self.locked("Hidden")
        code, said = self.check(self.app)
        self.assertEqual(code, 2, said)
        self.assertIn("没有查全", said)


if __name__ == "__main__":
    unittest.main()
# [裁:CarPlay同机 结束]
