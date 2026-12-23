//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import {
  Button,
  Checkbox,
  ConfirmDeleteDialog,
  Dialog,
  DialogContent,
  DialogDescription,
  DialogHeader,
  DialogTitle,
  DialogTrigger,
  Field,
  Input,
  Label,
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
  useOpenState,
} from "@schmiedmayerlab/grove-design-system";
import { CalendarSync } from "lucide-react";
import { useState, type ComponentProps, type ReactNode } from "react";
import { FeaturedIconContainer } from "@/components/ui/FeaturedIconContainer";
import { FieldLabel } from "@/components/ui/FieldLabel";
import { TimeInput, type TimeInputValue } from "@/components/ui/TimeInput";
import type {
  RepetitionPattern,
  StudyLifecycleEvent,
} from "@/lib/api/generated/types.gen";
import { useStudyReadOnly } from "@/lib/studyReadOnly";
import { cn } from "@/utils/cn";
import { enhanceField } from "@/utils/enhanceField";
import { formatSchedule } from "../../lib/formatSchedule";
import {
  COMPLETION_POLICY_OPTIONS,
  EVENT_TYPE_OPTIONS,
  extractScheduleTime,
  makeOnceDefinition,
  makeRepeatedDefinition,
  REPEAT_PATTERN_OPTIONS,
  SCHEDULE_TYPE_OPTIONS,
  WEEKDAY_OPTIONS,
  type SelectOption,
} from "../../lib/scheduleTransforms";
import { useScheduleForm } from "../../lib/useScheduleForm";

const OptionsSelect = ({
  options,
  placeholder,
  ...props
}: Omit<ComponentProps<typeof Select>, "children"> & {
  options: readonly SelectOption[];
  placeholder?: string;
}) => (
  <Select {...props}>
    <SelectTrigger>
      <SelectValue placeholder={placeholder} />
    </SelectTrigger>
    <SelectContent>
      {options.map((option) => (
        <SelectItem key={option.value} value={option.value}>
          {option.label}
        </SelectItem>
      ))}
    </SelectContent>
  </Select>
);

const FormRow = ({
  children,
  className,
}: {
  children: ReactNode;
  className?: string;
}) => (
  <div
    className={cn(
      "border-border-tertiary bg-layer flex gap-8 border-b px-6 pt-6",
      className,
    )}
  >
    {children}
  </div>
);

export const ScheduleDialog = () => {
  const dialog = useOpenState();
  const [scheduleTimeIncomplete, setScheduleTimeIncomplete] = useState(false);
  const [reminderTimeIncomplete, setReminderTimeIncomplete] = useState(false);
  const {
    form,
    hasExistingSchedule,
    components,
    submitSchedule,
    removeSchedule,
  } = useScheduleForm();
  const formValues = form.watch();
  const readOnly = useStudyReadOnly();

  const scheduleDefinition = formValues.scheduleDefinition;
  const isOnce = scheduleDefinition.type === "once";
  const { hour, minute, isCompletedTask } =
    extractScheduleTime(scheduleDefinition);

  const isWeekly = !isOnce && scheduleDefinition.pattern.type === "weekly";
  const isMonthly = !isOnce && scheduleDefinition.pattern.type === "monthly";

  const incompleteTime = scheduleTimeIncomplete || reminderTimeIncomplete;
  const handleSubmit = form.handleSubmit((data) => {
    if (!incompleteTime) submitSchedule(data, dialog.close);
  });

  const deleteDialog = useOpenState();
  const handleDelete = () => {
    removeSchedule(() => {
      dialog.close();
    });
    deleteDialog.close();
  };

  const setTime = (time: TimeInputValue | undefined) => {
    setScheduleTimeIncomplete(!time);
    if (!time) return;
    const { hours, minutes } = time;
    if (scheduleDefinition.type === "once") {
      form.setValue(
        "scheduleDefinition.pattern.time",
        {
          hour: hours,
          minute: minutes,
          second: 0,
        },
        { shouldDirty: true },
      );
    } else {
      form.setValue("scheduleDefinition.pattern.hour", hours, {
        shouldDirty: true,
      });
      form.setValue("scheduleDefinition.pattern.minute", minutes, {
        shouldDirty: true,
      });
    }
  };

  const switchScheduleType = (scheduleType: string) => {
    switch (scheduleType) {
      case "once": {
        form.setValue("scheduleDefinition", makeOnceDefinition(hour, minute), {
          shouldDirty: true,
        });
        return;
      }
      case "repeated": {
        form.setValue(
          "scheduleDefinition",
          makeRepeatedDefinition("daily", hour, minute),
          { shouldDirty: true },
        );
        return;
      }
    }
  };

  const switchEventType = (eventType: string) => {
    form.setValue(
      "scheduleDefinition.pattern.event",
      {
        type: eventType,
        ...(eventType === "completedTask" && { componentId: "" }),
      } as StudyLifecycleEvent,
      { shouldDirty: true },
    );
  };

  const switchRepeatPattern = (repeatPatternType: string) => {
    form.setValue(
      "scheduleDefinition",
      makeRepeatedDefinition(
        repeatPatternType as RepetitionPattern["type"],
        hour,
        minute,
      ),
      { shouldDirty: true },
    );
  };

  // Without edit access the schedule is shown as text.
  if (readOnly) {
    return (
      <p className="text-text-secondary text-sm">
        {hasExistingSchedule ? formatSchedule(formValues) : "No schedule"}
      </p>
    );
  }

  return (
    <>
      <Dialog
        open={dialog.isOpen}
        onOpenChange={(open) => {
          if (open) {
            setScheduleTimeIncomplete(false);
            setReminderTimeIncomplete(false);
          }
          dialog.setIsOpen(open);
        }}
      >
        <DialogTrigger asChild>
          <Button variant="outline" size="sm" className="text-sm">
            {hasExistingSchedule ? "Edit schedule" : "Add schedule"}
          </Button>
        </DialogTrigger>
        <DialogContent
          size="3xl"
          className="max-h-[calc(100dvh-2rem)] overflow-y-auto px-0"
        >
          <form onSubmit={handleSubmit}>
            <DialogHeader className="items-center px-6 pb-6 sm:items-start">
              <FeaturedIconContainer
                icon={CalendarSync}
                className="border-border-tertiary mb-4 size-8 rounded-lg shadow-xs"
              />
              <DialogTitle className="leading-none">Schedule</DialogTitle>
              <DialogDescription>
                Define when this component becomes active during the study.
              </DialogDescription>
            </DialogHeader>

            <FormRow className="border-y">
              <Field
                control={form.control}
                name="scheduleDefinition.type"
                label={
                  <FieldLabel
                    title="Schedule type"
                    description="Fire once or repeat on a pattern."
                  />
                }
                className="flex-1"
                render={({ field: { value, ...field } }) => (
                  <OptionsSelect
                    onValueChange={switchScheduleType}
                    value={value}
                    options={SCHEDULE_TYPE_OPTIONS}
                    {...field}
                  />
                )}
              />
              {isOnce ?
                <Field
                  key="eventType"
                  control={form.control}
                  name="scheduleDefinition.pattern.event.type"
                  label={
                    <FieldLabel
                      title="Trigger event"
                      description="The study event that triggers this schedule."
                    />
                  }
                  className="flex-1"
                  render={({ field: { onChange: _onChange, ...field } }) => (
                    <OptionsSelect
                      onValueChange={switchEventType}
                      options={EVENT_TYPE_OPTIONS}
                      {...field}
                    />
                  )}
                />
              : <Field
                  key="repeatPattern"
                  control={form.control}
                  name="scheduleDefinition.pattern.type"
                  label={
                    <FieldLabel
                      title="Repeat pattern"
                      description="How often the schedule recurs."
                    />
                  }
                  className="flex-1"
                  render={({ field: { value, ...field } }) => (
                    <OptionsSelect
                      onValueChange={switchRepeatPattern}
                      value={value}
                      options={REPEAT_PATTERN_OPTIONS}
                      {...field}
                    />
                  )}
                />
              }
            </FormRow>

            {isOnce && (
              <FormRow>
                {isCompletedTask && (
                  <Field
                    control={form.control}
                    name="scheduleDefinition.pattern.event.componentId"
                    label={
                      <FieldLabel
                        title="Component"
                        description="The component whose completion triggers this."
                      />
                    }
                    className="flex-1"
                    render={({ field: { onChange, value, ...field } }) => (
                      <OptionsSelect
                        onValueChange={onChange}
                        value={typeof value === "string" ? value : ""}
                        placeholder="Select component"
                        options={components
                          .filter(
                            (component) =>
                              component.type !== "healthDataCollection",
                          )
                          .map((component) => ({
                            value: component.id,
                            label: component.name,
                          }))}
                        {...field}
                      />
                    )}
                  />
                )}
                <Field
                  control={form.control}
                  name="scheduleDefinition.pattern.offsetInDays"
                  label={
                    <FieldLabel
                      title="Delay"
                      description="Days after the event before this fires."
                    />
                  }
                  className="flex-1"
                  render={({ field }) => (
                    <Input
                      type="number"
                      placeholder="0"
                      {...enhanceField(field, { valueAsNumber: true })}
                    />
                  )}
                />
                {!isCompletedTask && <div className="flex-1" />}
              </FormRow>
            )}

            {!isOnce && (
              <FormRow>
                <Field
                  control={form.control}
                  name="scheduleDefinition.pattern.interval"
                  label={
                    <FieldLabel
                      title="Repeat interval"
                      description="The spacing between each occurrence."
                    />
                  }
                  className="flex-1"
                  render={({ field }) => (
                    <Input
                      type="number"
                      {...enhanceField(field, { valueAsNumber: true })}
                    />
                  )}
                />
                {isWeekly && (
                  <Field
                    control={form.control}
                    name="scheduleDefinition.pattern.weekday"
                    label={
                      <FieldLabel
                        title="Weekday"
                        description="Day of the week (optional)."
                      />
                    }
                    className="flex-1"
                    render={({ field: { onChange, value, ...field } }) => (
                      <OptionsSelect
                        onValueChange={onChange}
                        value={typeof value === "string" ? value : ""}
                        placeholder="Any"
                        options={WEEKDAY_OPTIONS}
                        {...field}
                      />
                    )}
                  />
                )}
                {isMonthly && (
                  <Field
                    control={form.control}
                    name="scheduleDefinition.pattern.day"
                    label={
                      <FieldLabel
                        title="Day of month"
                        description="Day of the month (optional)."
                      />
                    }
                    className="flex-1"
                    render={({ field }) => (
                      <Input
                        type="number"
                        placeholder="Any"
                        {...enhanceField(field, { valueAsNumber: true })}
                      />
                    )}
                  />
                )}
              </FormRow>
            )}

            <FormRow>
              <div className="flex-1">
                <Label htmlFor="scheduleTime" className="mb-2 flex">
                  <FieldLabel
                    title="Schedule time"
                    description="Time of day for the schedule."
                  />
                </Label>
                <TimeInput
                  id="scheduleTime"
                  value={
                    scheduleTimeIncomplete ? null : (
                      { hours: hour, minutes: minute }
                    )
                  }
                  aria-invalid={scheduleTimeIncomplete}
                  aria-describedby={
                    scheduleTimeIncomplete ? "scheduleTimeError" : undefined
                  }
                  onChange={setTime}
                />
                <div
                  role="status"
                  className="text-text-critical mt-1.5 mb-1 min-h-5 text-xs leading-none"
                >
                  {scheduleTimeIncomplete && (
                    <p id="scheduleTimeError">
                      Enter a complete schedule time.
                    </p>
                  )}
                </div>
              </div>
              <Field
                control={form.control}
                name="completionPolicy"
                label={
                  <FieldLabel
                    title="Completion policy"
                    description="When users can mark tasks as complete."
                  />
                }
                className="flex-1"
                render={({ field: { onChange, ...field } }) => (
                  <OptionsSelect
                    onValueChange={onChange}
                    options={COMPLETION_POLICY_OPTIONS}
                    {...field}
                  />
                )}
              />
            </FormRow>

            {!isOnce && (
              <FormRow>
                <Field
                  control={form.control}
                  name="scheduleDefinition.offset.day"
                  label={
                    <FieldLabel
                      title="Start delay"
                      description="Days after enrollment before the schedule activates."
                    />
                  }
                  className="flex-1"
                  render={({ field }) => (
                    <Input
                      type="number"
                      placeholder="0"
                      {...enhanceField(field, { valueAsNumber: true })}
                    />
                  )}
                />
                <div className="flex-1" />
              </FormRow>
            )}

            <div className="border-border-tertiary bg-layer flex items-center gap-3 border-b px-6 py-4">
              <Field
                control={form.control}
                name="notification"
                render={({
                  field: { value, onChange, ref, name, disabled },
                }) => (
                  <div className="flex items-center gap-3">
                    <Checkbox
                      id="notification"
                      ref={ref}
                      name={name}
                      disabled={disabled}
                      checked={value}
                      onCheckedChange={(checked) => {
                        onChange(checked);
                        if (checked !== true) {
                          setReminderTimeIncomplete(false);
                          form.setValue("reminderTime", undefined, {
                            shouldDirty: true,
                          });
                        }
                      }}
                    />
                    <Label htmlFor="notification" className="cursor-pointer">
                      Enable notifications
                    </Label>
                  </div>
                )}
              />
            </div>

            {formValues.notification && (
              <div className="border-border-tertiary bg-layer flex flex-wrap items-center gap-3 border-b px-6 py-4">
                <Checkbox
                  id="reminderTime"
                  checked={formValues.reminderTime !== undefined}
                  onCheckedChange={(checked) => {
                    setReminderTimeIncomplete(false);
                    form.setValue(
                      "reminderTime",
                      checked === true ?
                        { hour, minute, second: 0 }
                      : undefined,
                      { shouldDirty: true },
                    );
                  }}
                />
                <Label htmlFor="reminderTime" className="cursor-pointer">
                  Remind at a set time
                </Label>
                {formValues.reminderTime && (
                  <TimeInput
                    aria-label="Reminder time"
                    className="w-32"
                    value={
                      reminderTimeIncomplete ? null : (
                        {
                          hours: formValues.reminderTime.hour,
                          minutes: formValues.reminderTime.minute ?? 0,
                        }
                      )
                    }
                    aria-invalid={reminderTimeIncomplete}
                    aria-describedby={
                      reminderTimeIncomplete ? "reminderTimeError" : undefined
                    }
                    onChange={(time) => {
                      setReminderTimeIncomplete(!time);
                      if (!time) return;
                      const { hours, minutes } = time;
                      form.setValue(
                        "reminderTime",
                        { hour: hours, minute: minutes, second: 0 },
                        { shouldDirty: true },
                      );
                    }}
                  />
                )}
                <div className="w-full">
                  <div role="status" className="text-text-critical text-sm">
                    {reminderTimeIncomplete && (
                      <p id="reminderTimeError">
                        Enter a complete reminder time.
                      </p>
                    )}
                  </div>
                  <p className="text-text-tertiary text-sm">
                    {formValues.reminderTime ?
                      "The reminder fires at this time on each occurrence's day, in the study's time zone."
                    : "The reminder fires at the schedule time."}
                  </p>
                </div>
              </div>
            )}

            <div className="flex items-center justify-between gap-4 px-6 pt-6">
              <p className="text-text-tertiary text-sm">
                {!incompleteTime &&
                  form.formState.isValid &&
                  formatSchedule(formValues)}
              </p>
              <div className="flex gap-4">
                {hasExistingSchedule && (
                  <Button
                    type="button"
                    variant="ghost"
                    size="sm"
                    onClick={deleteDialog.open}
                  >
                    Delete
                  </Button>
                )}
                <Button
                  type="submit"
                  variant="default"
                  size="sm"
                  disabled={incompleteTime}
                >
                  {hasExistingSchedule ? "Save schedule" : "Add schedule"}
                </Button>
              </div>
            </div>
          </form>
        </DialogContent>
      </Dialog>
      <ConfirmDeleteDialog
        open={deleteDialog.isOpen}
        onOpenChange={deleteDialog.setIsOpen}
        entityName="schedule"
        onDelete={handleDelete}
      />
    </>
  );
};
