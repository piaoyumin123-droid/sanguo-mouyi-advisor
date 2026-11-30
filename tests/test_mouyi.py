#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
「三国谋弈」算牌、对手范围反推与决策引擎完备单元测试
覆盖需求条目：R1.1（35,960 全组合恒等式与 6选4 成阵）、R1.2（对手范围收窄与 Outs）、
R1.3（争夺池赔率与行动指令）、R1.4（规则预设与 1阶王牌开关切换）、R1.5（非法输入拦截）。
"""

import itertools
import unittest

from mouyi_engine import (
    ActiveOpponentSpec,
    FULL_DECK,
    ORDER_CLASSIC,
    ORDER_RARITY,
    OpponentStats,
    RuleConfig,
    calculate_advice,
    classify_4cards_raw,
    evaluate_best_4,
    get_blind_schedule,
    get_default_preflop_call,
    get_role_position_info,
    infer_opponent_profile,
    parse_card_list,
)


class TestMouyiEngine(unittest.TestCase):
    """三国谋弈核心数学模型与博弈逻辑测试套件"""

    def test_r1_1_deck_32_combinatorics_exact_35960(self) -> None:
        """[R1.1] 验证 32 选 4 全部 35,960 种武将组合的阵势分类精确吻合组合数学理论值"""
        counts = {k: 0 for k in ORDER_RARITY}
        for comb in itertools.combinations(FULL_DECK, 4):
            cat_key, _ = classify_4cards_raw(comb, ace_one=False)
            counts[cat_key] += 1

        self.assertEqual(sum(counts.values()), 35960)
        self.assertEqual(counts["QUADS"], 8)
        self.assertEqual(counts["STRAIGHT_FLUSH"], 20)
        self.assertEqual(counts["FLUSH"], 260)
        self.assertEqual(counts["TRIPS"], 896)
        self.assertEqual(counts["TWO_PAIR"], 1008)
        self.assertEqual(counts["STRAIGHT"], 1260)
        self.assertEqual(counts["ONE_PAIR"], 16128)
        self.assertEqual(counts["HIGH_CARD"], 16380)

    def test_r1_1_best_4_of_6_selection(self) -> None:
        """[R1.1] 验证从 2张底牌 + 4张公牌（共6张）中自动提取最强 4 将成阵"""
        cards = parse_card_list(["魏8", "魏7", "魏5", "蜀8", "吴8", "魏2"])
        _, best_cat, best4 = evaluate_best_4(cards, RuleConfig(order_mode="rarity"))
        self.assertEqual(best_cat, "FLUSH")
        self.assertEqual([c.label for c in best4], ["魏8", "魏7", "魏5", "魏2"])

    def test_r1_2_opponent_range_narrowing_without_seeing_cards(self) -> None:
        """[R1.2] 验证不看对手手牌时，对手重注增兵比平跟显著收紧范围"""
        hero = parse_card_list(["W6", "S5"])
        board = parse_card_list(["U6", "Q2", "W8"])
        res_passive = calculate_advice(
            hero_cards=hero, board_cards=board, opponents=1, aggression="passive", pot=2000, to_call=400, seed=42
        )
        res_heavy = calculate_advice(
            hero_cards=hero, board_cards=board, opponents=1, aggression="heavy", pot=2000, to_call=400, seed=42
        )
        self.assertLess(res_heavy.equity_pct, res_passive.equity_pct)
        self.assertLess(res_heavy.elapsed_ms, 250.0)

    def test_r1_2_outs_calculation_on_flop(self) -> None:
        """[R1.2] 验证首轮 2 张公共牌翻出后，同阵营听牌能准确统计补张（Outs）"""
        hero = parse_card_list(["蜀8", "蜀6"])
        board = parse_card_list(["蜀3", "魏7"])
        res = calculate_advice(hero_cards=hero, board_cards=board, opponents=2, pot=1500, to_call=0, seed=7)
        flush_groups = [g for g in res.outs_summary if g.target_category == "FLUSH"]
        self.assertEqual(len(flush_groups), 1)
        self.assertEqual(len(flush_groups[0].cards), 5)

    def test_r1_3_pot_odds_and_free_check_logic(self) -> None:
        """[R1.3] 验证免费看牌、垃圾牌止损、顶级坚果牌主动增兵/全军出击"""
        weak_hero = parse_card_list(["W1", "S3"])
        strong_board = parse_card_list(["U8", "Q7", "U6"])
        free_res = calculate_advice(hero_cards=weak_hero, board_cards=strong_board, opponents=2, pot=2000, to_call=0, seed=1)
        self.assertEqual(free_res.recommended_action, "待命")
        fold_res = calculate_advice(
            hero_cards=weak_hero, board_cards=strong_board, opponents=2, aggression="heavy", pot=3000, to_call=3000, seed=1
        )
        self.assertEqual(fold_res.recommended_action, "放弃")
        quads_hero = parse_card_list(["W8", "S8"])
        quads_board = parse_card_list(["U8", "Q8", "W2", "S3"])
        nuts_res = calculate_advice(
            hero_cards=quads_hero, board_cards=quads_board, opponents=1, aggression="raise", pot=8000, to_call=2000, hero_stack=12000
        )
        self.assertEqual(nuts_res.equity_pct, 100.0)
        self.assertIn(nuts_res.recommended_action, ("增兵", "全军出击"))

    def test_r1_6_anti_bluffer_and_anti_maniac_and_top3_icm(self) -> None:
        """[R1.6] 验证针对偷鸡怪、赌狗与保三泡沫期 ICM"""
        hero = parse_card_list(["魏8", "蜀7"])
        board = parse_card_list(["吴8", "群3", "魏2"])
        vs_maniac = calculate_advice(
            hero_cards=hero, board_cards=board, opponents=1, aggression="heavy",
            player_style="maniac", alive_players=3, pot=6000, to_call=4000, hero_stack=20000, seed=99
        )
        vs_nit = calculate_advice(
            hero_cards=hero, board_cards=board, opponents=1, aggression="heavy",
            player_style="nit", alive_players=3, pot=6000, to_call=4000, hero_stack=20000, seed=99
        )
        self.assertGreater(vs_maniac.equity_pct, vs_nit.equity_pct + 10.0)
        vs_bluffer = calculate_advice(
            hero_cards=hero, board_cards=board, opponents=1, aggression="raise",
            player_style="bluffer", alive_players=5, pot=4000, to_call=1000, hero_stack=25000, seed=99
        )
        self.assertEqual(vs_bluffer.recommended_action, "补兵")
        self.assertEqual(vs_bluffer.confidence_tag, "抓鸡诱敌")
        icm_bubble_4 = calculate_advice(
            hero_cards=hero, board_cards=board, opponents=1, aggression="heavy",
            alive_players=4, pot=10000, to_call=10000, hero_stack=15000, seed=11
        )
        icm_top3_locked = calculate_advice(
            hero_cards=hero, board_cards=board, opponents=1, aggression="heavy",
            alive_players=3, pot=10000, to_call=10000, hero_stack=15000, seed=11
        )
        self.assertGreater(icm_bubble_4.required_equity_pct, icm_top3_locked.required_equity_pct + 7.0)

    def test_r1_7_blind_schedule_and_roles_and_heads_up_order(self) -> None:
        """[R1.7] 验证涨盲表、角色补齐额度及 2人vs多人行动顺位规则"""
        for r in range(1, 7):
            s = get_blind_schedule(r, alive_players=6)
            self.assertEqual((s.ante, s.vanguard_bet, s.rearguard_bet, s.initial_pot), (500, 500, 1000, 4500))
        self.assertEqual(get_blind_schedule(7, 5).rearguard_bet, 2000)
        self.assertEqual(get_blind_schedule(10, 4).rearguard_bet, 5000)
        self.assertEqual(get_blind_schedule(11, 3).rearguard_bet, 10000)
        self.assertEqual(get_blind_schedule(12, 3).rearguard_bet, 20000)
        _, _, rear_pre_last = get_role_position_info(alive_players=5, hero_role="rearguard", board_count=0)
        _, _, lead_post_last = get_role_position_info(alive_players=5, hero_role="leader", board_count=2)
        self.assertTrue(rear_pre_last)
        self.assertTrue(lead_post_last)
        s_hu = get_blind_schedule(6, alive_players=2)
        self.assertEqual(get_default_preflop_call(s_hu, "leader"), 500)
        self.assertEqual(get_default_preflop_call(s_hu, "rearguard"), 0)

    def test_r1_8_and_r1_9_uncommitted_bets_and_auto_profiler(self) -> None:
        """[R1.8, R1.9] 验证中央争夺池与未入池筹码分离及自动风格推理"""
        s1 = get_blind_schedule(1, alive_players=6)
        self.assertEqual(s1.center_pot, 3000)
        self.assertEqual(s1.initial_pot, 4500)
        res_sep = calculate_advice(
            hero_cards=parse_card_list(["魏8", "蜀8"]),
            board_cards=parse_card_list(["吴7", "群2"]),
            pot=3000, uncommitted_bets=3500, to_call=1000,
            active_opponent_specs=[
                ActiveOpponentSpec(seat_id=2, style="maniac", aggression="raise"),
                ActiveOpponentSpec(seat_id=5, style="station", aggression="passive"),
            ],
            seed=7,
        )
        self.assertEqual(res_sep.effective_pot, 6500)
        self.assertAlmostEqual(res_sep.pot_odds_pct, 13.3, places=1)
        self.assertEqual(infer_opponent_profile(OpponentStats(seat_id=2, hands_played=4, vpip_hands=4, raise_count=2, allin_count=2)).style_code, "maniac")
        self.assertEqual(infer_opponent_profile(OpponentStats(seat_id=3, hands_played=4, vpip_hands=2, call_check_count=1, raise_count=2, showdown_bluffs=1)).style_code, "bluffer")
        self.assertEqual(infer_opponent_profile(OpponentStats(seat_id=4, hands_played=5, vpip_hands=4, call_check_count=6, raise_count=0, fold_count=1)).style_code, "station")
        self.assertEqual(infer_opponent_profile(OpponentStats(seat_id=5, hands_played=6, vpip_hands=1, fold_count=5, call_check_count=1)).style_code, "nit")

    def test_r1_4_rule_order_and_ace_one_toggle(self) -> None:
        """[R1.4] 验证规则预设与 1阶王牌开关切换"""
        straight_4 = parse_card_list(["W8", "S7", "U6", "Q5"])
        trips_4 = parse_card_list(["W4", "S4", "U4", "Q2"])
        s_rar, _, _ = evaluate_best_4(straight_4, RuleConfig(order_mode="rarity"))
        t_rar, _, _ = evaluate_best_4(trips_4, RuleConfig(order_mode="rarity"))
        self.assertGreater(t_rar, s_rar)
        s_cls, _, _ = evaluate_best_4(straight_4, RuleConfig(order_mode="classic"))
        t_cls, _, _ = evaluate_best_4(trips_4, RuleConfig(order_mode="classic"))
        self.assertGreater(s_cls, t_cls)

    def test_r1_5_invalid_inputs_rejected_cleanly(self) -> None:
        """[R1.5] 验证异常输入拦截"""
        with self.assertRaisesRegex(ValueError, "重复武将牌"):
            parse_card_list(["魏8", "W8"])
        with self.assertRaisesRegex(ValueError, "1~8"):
            parse_card_list(["魏9"])
        with self.assertRaisesRegex(ValueError, "公共武将数量不合法"):
            calculate_advice(parse_card_list(["W8", "S8"]), parse_card_list(["U7"]))
        with self.assertRaisesRegex(ValueError, "不能为负数"):
            calculate_advice(parse_card_list(["W8", "S8"]), [], pot=-100)


if __name__ == "__main__":
    unittest.main()
