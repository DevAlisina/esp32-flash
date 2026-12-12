import unittest
from board import levels


class ResetCircuitTest(unittest.TestCase):
    def test_truth_table(self):
        self.assertEqual([levels(x) for x in range(4)],
                         [(True, True), (True, False),
                          (False, True), (True, True)])


if __name__ == "__main__":
    unittest.main()
