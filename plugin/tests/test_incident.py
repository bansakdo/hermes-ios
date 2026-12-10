import sys
import pathlib
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
from hermes_app.incident import INCIDENT_JOB, incident_title, specific_title  # noqa: E402


class IncidentTitleTest(unittest.TestCase):
    def test_heading_form(self):
        self.assertEqual(incident_title("# 🔍 NAS NFS 마운트 감시 오류 분석\n\n- 원인: 끊김"), "NAS NFS 마운트 감시 오류 분석")

    def test_bold_form(self):
        self.assertEqual(incident_title("**🔍 NAS 감시 오류 분석**\n- 원인"), "NAS 감시 오류 분석")

    def test_brackets_and_emoji(self):
        self.assertEqual(incident_title("**🔍 [백업 작업] 오류 분석**\n본문"), "백업 작업 오류 분석")
        self.assertEqual(incident_title("## ⚠️ ✅ [날씨] 오류 분석"), "날씨 오류 분석")

    def test_missing_suffix_is_appended(self):
        self.assertEqual(incident_title("# NAS 감시\n본문"), "NAS 감시 오류 분석")

    def test_multi_incident(self):
        body = "# NAS 감시 오류 분석\n- a\n\n---\n\n# 백업 오류 분석\n- b\n\n---\n**날씨 오류 분석**\n- c"
        self.assertEqual(incident_title(body), "NAS 감시 외 2건 오류 분석")

    def test_sections_without_title_do_not_count(self):
        self.assertEqual(incident_title("# NAS 감시 오류 분석\n- a\n---\n그냥 문장"), "NAS 감시 오류 분석")

    def test_single_h1_with_subheadings(self):
        body = "# NAS 감시 외 1건 오류 분석\n\n## NAS 감시\n- a\n\n## 백업\n- b"
        self.assertEqual(incident_title(body), "NAS 감시 외 1건 오류 분석")

    def test_prompt_multi_format_not_double_counted(self):
        body = "# NAS 감시 외 1건 오류 분석\n\n## NAS 감시\n- a\n\n---\n\n## 백업\n- b"
        self.assertEqual(incident_title(body), "NAS 감시 외 1건 오류 분석")

    def test_no_title(self):
        self.assertIsNone(incident_title("원인은 디스크 부족"))
        self.assertIsNone(incident_title(""))
        self.assertIsNone(incident_title("# 🔍 \n본문"))

    def test_capped(self):
        title = incident_title("# " + "가" * 100)
        self.assertEqual(len(title), 60)
        self.assertTrue(title.endswith("…"))

    def test_specific_title_only_replaces_generic(self):
        self.assertEqual(specific_title(INCIDENT_JOB, "# NAS 오류 분석"), "NAS 오류 분석")
        self.assertEqual(specific_title(INCIDENT_JOB, "본문"), INCIDENT_JOB)
        self.assertEqual(specific_title("NAS 감시", "# 다른 오류 분석"), "NAS 감시")


if __name__ == "__main__":
    unittest.main()
