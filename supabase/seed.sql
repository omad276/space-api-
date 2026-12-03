-- =============================================================================
-- Reference seed data. Idempotent: safe to run repeatedly (ON CONFLICT on slug).
-- Run by `supabase db reset` automatically; or `psql -f supabase/seed.sql`.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- Sectors
-- -----------------------------------------------------------------------------
insert into identity.sectors (slug, name_en, name_ar) values
  ('technology',          'Technology & Software',          'التكنولوجيا والبرمجيات'),
  ('fintech',             'Fintech',                        'التقنية المالية'),
  ('ecommerce',           'E-commerce & Retail',            'التجارة الإلكترونية والتجزئة'),
  ('food_beverage',       'Food & Beverage',                'الأغذية والمشروبات'),
  ('real_estate',         'Real Estate & PropTech',         'العقارات والتقنية العقارية'),
  ('media_content',       'Media & Content Creation',       'الإعلام وصناعة المحتوى'),
  ('design_creative',     'Design & Creative',              'التصميم والإبداع'),
  ('education',           'Education & EdTech',             'التعليم وتقنيات التعليم'),
  ('health_wellness',     'Health & Wellness',              'الصحة والعافية'),
  ('logistics',           'Logistics & Supply Chain',       'الخدمات اللوجستية وسلاسل الإمداد'),
  ('manufacturing',       'Manufacturing & Industrial',     'التصنيع والصناعة'),
  ('tourism_hospitality', 'Tourism & Hospitality',          'السياحة والضيافة'),
  ('events',              'Events & Entertainment',         'الفعاليات والترفيه'),
  ('sustainability',      'Sustainability & CleanTech',     'الاستدامة والتقنيات النظيفة'),
  ('professional_services','Professional Services',         'الخدمات المهنية')
on conflict (slug) do nothing;

-- -----------------------------------------------------------------------------
-- Skills
-- -----------------------------------------------------------------------------
insert into identity.skills (slug, category, name_en, name_ar) values
  ('frontend_development', 'engineering', 'Frontend Development',   'تطوير الواجهات الأمامية'),
  ('backend_development',  'engineering', 'Backend Development',    'تطوير الأنظمة الخلفية'),
  ('mobile_development',   'engineering', 'Mobile Development',     'تطوير تطبيقات الجوال'),
  ('data_engineering',     'engineering', 'Data Engineering',       'هندسة البيانات'),
  ('machine_learning',     'engineering', 'Machine Learning / AI',  'تعلم الآلة والذكاء الاصطناعي'),
  ('devops',               'engineering', 'DevOps & Cloud',         'العمليات السحابية'),
  ('cybersecurity',        'engineering', 'Cybersecurity',          'الأمن السيبراني'),
  ('ui_ux_design',         'design',      'UI/UX Design',           'تصميم واجهات وتجربة المستخدم'),
  ('graphic_design',       'design',      'Graphic Design',         'التصميم الجرافيكي'),
  ('interior_design',      'design',      'Interior Design',        'التصميم الداخلي'),
  ('video_production',     'content',     'Video Production',       'إنتاج الفيديو'),
  ('photography',          'content',     'Photography',            'التصوير الفوتوغرافي'),
  ('copywriting',          'content',     'Copywriting',            'كتابة المحتوى الإعلاني'),
  ('arabic_translation',   'content',     'Arabic/English Translation', 'الترجمة العربية/الإنجليزية'),
  ('digital_marketing',    'growth',      'Digital Marketing',      'التسويق الرقمي'),
  ('seo',                  'growth',      'SEO',                    'تحسين محركات البحث'),
  ('sales',                'growth',      'Sales & Business Development', 'المبيعات وتطوير الأعمال'),
  ('community_management', 'growth',      'Community Management',   'إدارة المجتمعات'),
  ('product_management',   'business',    'Product Management',     'إدارة المنتجات'),
  ('project_management',   'business',    'Project Management',     'إدارة المشاريع'),
  ('financial_modeling',   'business',    'Financial Modeling',     'النمذجة المالية'),
  ('fundraising',          'business',    'Fundraising',            'جمع التمويل'),
  ('legal_compliance',     'business',    'Legal & Compliance',     'الشؤون القانونية والامتثال'),
  ('operations',           'business',    'Operations',             'إدارة العمليات'),
  ('event_management',     'operations',  'Event Management',       'إدارة الفعاليات'),
  ('culinary',             'operations',  'Culinary Arts',          'فنون الطهي'),
  ('procurement',          'operations',  'Procurement',            'المشتريات')
on conflict (slug) do nothing;

-- -----------------------------------------------------------------------------
-- Amenities
-- -----------------------------------------------------------------------------
insert into marketplace.amenities (slug, name_en, name_ar) values
  ('wifi',              'High-speed Wi-Fi',      'إنترنت عالي السرعة'),
  ('parking',           'Parking',               'مواقف سيارات'),
  ('metro_access',      'Metro Access',          'قرب المترو'),
  ('air_conditioning',  'Air Conditioning',      'تكييف'),
  ('projector',         'Projector / Screen',    'جهاز عرض / شاشة'),
  ('whiteboard',        'Whiteboard',            'سبورة بيضاء'),
  ('video_conferencing','Video Conferencing',    'مؤتمرات الفيديو'),
  ('printer',           'Printing & Scanning',   'طباعة ومسح ضوئي'),
  ('kitchen',           'Kitchen / Pantry',      'مطبخ'),
  ('coffee',            'Coffee & Tea',          'قهوة وشاي'),
  ('reception',         'Reception Service',     'خدمة الاستقبال'),
  ('access_24_7',       '24/7 Access',           'دخول على مدار الساعة'),
  ('prayer_room',       'Prayer Room',           'مصلى'),
  ('wheelchair_access', 'Wheelchair Accessible', 'مناسب لذوي الهمم'),
  ('lockers',           'Lockers',               'خزائن'),
  ('phone_booth',       'Phone Booths',          'كبائن هاتف'),
  ('event_av',          'Event AV System',       'نظام صوت وصورة للفعاليات'),
  ('loading_dock',      'Loading Dock',          'رصيف تحميل'),
  ('podcast_studio',    'Podcast Studio',        'استوديو بودكاست'),
  ('showers',           'Showers',               'دشات')
on conflict (slug) do nothing;

-- -----------------------------------------------------------------------------
-- Locations: UAE > Dubai > districts (geohash is computed by trigger)
-- -----------------------------------------------------------------------------
insert into identity.locations (kind, slug, country, name_en, name_ar, lat, lng, timezone)
values ('country', 'ae', 'AE', 'United Arab Emirates', 'الإمارات العربية المتحدة', 24.4539, 54.3773, 'Asia/Dubai')
on conflict (slug) do nothing;

insert into identity.locations (kind, slug, parent_id, country, city, name_en, name_ar, lat, lng, timezone)
select 'city', 'ae-dubai', id, 'AE', 'Dubai', 'Dubai', 'دبي', 25.2048, 55.2708, 'Asia/Dubai'
  from identity.locations where slug = 'ae'
on conflict (slug) do nothing;

insert into identity.locations (kind, slug, parent_id, country, city, district, name_en, name_ar, lat, lng, timezone)
select 'district', 'ae-dubai-' || d.slug, c.id, 'AE', 'Dubai', d.name_en, d.name_en, d.name_ar, d.lat, d.lng, 'Asia/Dubai'
  from identity.locations c
 cross join (values
   ('downtown',            'Downtown Dubai',               'وسط مدينة دبي',            25.1972, 55.2744),
   ('business-bay',        'Business Bay',                 'الخليج التجاري',           25.1850, 55.2650),
   ('difc',                'DIFC',                         'مركز دبي المالي العالمي',  25.2110, 55.2799),
   ('dubai-marina',        'Dubai Marina',                 'دبي مارينا',               25.0805, 55.1403),
   ('jlt',                 'Jumeirah Lakes Towers',        'أبراج بحيرات جميرا',       25.0693, 55.1413),
   ('internet-city',       'Dubai Internet City',          'مدينة دبي للإنترنت',       25.0955, 55.1600),
   ('media-city',          'Dubai Media City',             'مدينة دبي للإعلام',        25.0930, 55.1530),
   ('knowledge-park',      'Dubai Knowledge Park',         'دبي نوليدج بارك',          25.1010, 55.1640),
   ('al-barsha',           'Al Barsha',                    'البرشاء',                  25.1120, 55.2000),
   ('al-quoz',             'Al Quoz',                      'القوز',                    25.1380, 55.2370),
   ('d3',                  'Dubai Design District',        'حي دبي للتصميم',           25.1870, 55.2970),
   ('jumeirah',            'Jumeirah',                     'جميرا',                    25.2070, 55.2500),
   ('palm-jumeirah',       'Palm Jumeirah',                'نخلة جميرا',               25.1124, 55.1390),
   ('jvc',                 'Jumeirah Village Circle',      'قرية جميرا الدائرية',      25.0590, 55.2060),
   ('silicon-oasis',       'Dubai Silicon Oasis',          'واحة دبي للسيليكون',       25.1180, 55.3800),
   ('deira',               'Deira',                        'ديرة',                     25.2710, 55.3075),
   ('bur-dubai',           'Bur Dubai',                    'بر دبي',                   25.2532, 55.2972),
   ('al-karama',           'Al Karama',                    'الكرامة',                  25.2440, 55.3040),
   ('dubai-south',         'Dubai South',                  'دبي الجنوب',               24.8960, 55.1610),
   ('dip',                 'Dubai Investments Park',       'مجمع دبي للاستثمار',       24.9850, 55.1700)
 ) as d(slug, name_en, name_ar, lat, lng)
 where c.slug = 'ae-dubai'
on conflict (slug) do nothing;
