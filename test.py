import random
import string

CHARSET = (
    string.ascii_lowercase
    + string.ascii_uppercase
    + string.digits
    + string.punctuation
)


def adaptive_unlimited_crack(
    target: str, max_iterations: int = 15000, initial_max_len: int = 12
):
    if not target:
        print("Target cannot be empty.")
        return

    print(
        f"Charset size: {len(CHARSET)} characters (unknown target length)\n"
    )

    length_weights = {L: 1.0 / (L**0.5) for L in range(1, initial_max_len + 1)}
    char_weights = []

    def normalize(weight_dict: dict):
        # Prevent floating-point overflow by keeping probabilities summed to 1.0
        total = sum(weight_dict.values())
        if total > 0:
            for k in weight_dict:
                weight_dict[k] /= total

    def ensure_capacity(needed_length: int):
        current_max = max(length_weights.keys())
        while current_max < needed_length:
            current_max += 1
            length_weights[current_max] = 1.0 / (current_max**0.5)
        normalize(length_weights)

        while len(char_weights) < needed_length:
            slot_dict = {ch: 1.0 for ch in CHARSET}
            normalize(slot_dict)
            char_weights.append(slot_dict)

    ensure_capacity(initial_max_len)
    tested = set()

    for iteration in range(1, max_iterations + 1):
        # Step A: Sample length
        lengths = list(length_weights.keys())
        l_probs = list(length_weights.values())
        chosen_len = random.choices(lengths, weights=l_probs, k=1)[0]
        ensure_capacity(chosen_len)

        # Step B: Sample characters
        attempts = 0
        while True:
            guess_chars = [
                random.choices(
                    list(char_weights[slot].keys()),
                    weights=list(char_weights[slot].values()),
                    k=1,
                )[0]
                for slot in range(chosen_len)
            ]
            guess = "".join(guess_chars)

            attempts += 1
            if guess not in tested or attempts > 50:
                tested.add(guess)
                break

        # Step C: Joint probability (already normalized!)
        len_prob = length_weights[chosen_len]
        char_prob = 1.0
        for slot, ch in enumerate(guess):
            char_prob *= char_weights[slot][ch]
        joint_prob = len_prob * char_prob

        # Step D: Evaluate similarity
        overlap = min(len(guess), len(target))
        matched_slots = sum(
            1 for i in range(overlap) if guess[i] == target[i]
        )
        similarity = (matched_slots / max(len(guess), len(target))) * 100
        progress = (iteration / max_iterations) * 100

        if guess == target:
            print(
                f"Iter {iteration:05d} ({progress:6.2f}%) | Len: {chosen_len:02d} | "
                f"Guess: {guess} | Match: {similarity:5.1f}% | Prob: {joint_prob:.2e} -> MATCHED!"
            )
            print(
                f"\nSuccess! Found '{guess}' (length {len(target)}) in {iteration} iterations."
            )
            return

        print(
            f"Iter {iteration:05d} ({progress:6.2f}%) | Len: {chosen_len:02d} | "
            f"Guess: {guess} | Match: {similarity:5.1f}% | Prob: {joint_prob:.2e} -> Updating..."
        )

        # Step E: Update & normalize weights so they never overflow to infinity
        if chosen_len == len(target):
            length_weights[chosen_len] *= 20.0
        else:
            length_weights[chosen_len] = max(
                1e-6, length_weights[chosen_len] * 0.75
            )
            if len(target) > max(length_weights.keys()):
                ensure_capacity(max(length_weights.keys()) + 4)
        normalize(length_weights)

        for slot in range(chosen_len):
            ch = guess[slot]
            if slot < len(target) and guess[slot] == target[slot]:
                char_weights[slot][ch] *= 25.0
            else:
                char_weights[slot][ch] = max(
                    1e-6, char_weights[slot][ch] * 0.85
                )
            normalize(char_weights[slot])

    print(f"\nStopped after {max_iterations} iterations without an exact match.")


adaptive_unlimited_crack(
    "Ishaan@8061", max_iterations=15000
)

