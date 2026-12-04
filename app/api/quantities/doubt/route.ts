import { NextRequest, NextResponse } from "next/server";
import { createClient } from "@/lib/supabase/server";
import { createClient as createServiceClient } from "@supabase/supabase-js";
import { buildQuantityDoubtSystemPrompt } from "@/lib/quantity/grounding";

export async function POST(req: NextRequest) {
  const { projectId, stageGroupKey, stageLabel, question } = await req.json();

  const supabase = await createClient();
  const {
    data: { user },
  } = await supabase.auth.getUser();
  if (!user) {
    return NextResponse.json({ error: "Not authenticated" }, { status: 401 });
  }

  if (!question || typeof question !== "string" || !question.trim()) {
    return NextResponse.json({ error: "A question is required." }, { status: 400 });
  }
  if (
    question.length > 2000 ||
    typeof projectId !== "string" ||
    typeof stageGroupKey !== "string" || stageGroupKey.length > 100 ||
    (stageLabel != null && (typeof stageLabel !== "string" || stageLabel.length > 100))
  ) {
    return NextResponse.json({ error: "That question is too long or malformed." }, { status: 400 });
  }

  const { data: membership } = await supabase
    .from("project_members")
    .select("user_id")
    .eq("project_id", projectId)
    .eq("user_id", user.id)
    .maybeSingle();
  if (!membership) {
    return NextResponse.json({ error: "Not a member of this project." }, { status: 403 });
  }

  const apiKey = process.env.ANTHROPIC_API_KEY;
  const supabaseUrl = process.env.NEXT_PUBLIC_SUPABASE_URL;
  const serviceKey = process.env.SUPABASE_SERVICE_ROLE_KEY;
  if (!apiKey || !supabaseUrl || !serviceKey) {
    return NextResponse.json({ error: "AI analysis is not configured yet." }, { status: 503 });
  }

  // Only the server writes answers. Members can read this table but cannot
  // insert into it, so nobody can forge an "AI answer" that teammates then see.
  const ledger = createServiceClient(supabaseUrl, serviceKey);

  // Reserve the question FIRST. The database trigger is the real daily cap and
  // runs under a lock, so parallel requests cannot all slip past it. If the cap
  // is reached this insert fails and no paid AI call ever happens.
  const { data: reservation, error: reserveError } = await ledger
    .from("quantity_doubt_messages")
    .insert({
      user_id: user.id,
      project_id: projectId,
      stage_group_key: stageGroupKey,
      question: question.trim(),
      answer: "",
    })
    .select("id")
    .single();

  if (reserveError || !reservation) {
    const limitHit = reserveError?.message?.includes("Daily question limit");
    return NextResponse.json(
      { error: limitHit ? "Daily question limit reached - please try again tomorrow." : "Could not save your question." },
      { status: limitHit ? 429 : 500 }
    );
  }

  const release = async () => {
    await ledger.from("quantity_doubt_messages").delete().eq("id", reservation.id);
  };

  try {
    const aiResp = await fetch("https://api.anthropic.com/v1/messages", {
      method: "POST",
      signal: AbortSignal.timeout(22_000),
      headers: {
        "x-api-key": apiKey,
        "anthropic-version": "2023-06-01",
        "content-type": "application/json",
      },
      body: JSON.stringify({
        model: "claude-sonnet-4-6",
        max_tokens: 500,
        system: buildQuantityDoubtSystemPrompt(stageLabel ?? stageGroupKey, stageGroupKey),
        messages: [{ role: "user", content: question.trim() }],
      }),
    });

    if (!aiResp.ok) {
      await release();
      return NextResponse.json({ error: "The AI service is busy - please try again." }, { status: 502 });
    }

    const aiData = await aiResp.json();
    const answer: string = aiData.content?.find((b: { type: string }) => b.type === "text")?.text ?? "";
    if (!answer.trim()) {
      await release();
      return NextResponse.json({ error: "The AI returned an empty answer - please try again." }, { status: 502 });
    }

    const { error: saveError } = await ledger
      .from("quantity_doubt_messages")
      .update({ answer })
      .eq("id", reservation.id);
    if (saveError) {
      return NextResponse.json({ error: "Got an answer but could not save it.", answer }, { status: 500 });
    }

    return NextResponse.json({ answer });
  } catch {
    await release();
    return NextResponse.json({ error: "Something went wrong - please try again." }, { status: 500 });
  }
}
